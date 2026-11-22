#!/bin/sh
# HTTP benchmark on two temporary AWS instances in one cluster placement
# group: a server (examples/hello_server.mojo, with Rust hyper and Go
# net/http as references) and a load generator, talking over the private
# network so the network isn't the bottleneck.
#
#   AWS_PROFILE=name scripts/aws-bench.sh
#   AWS_PROFILE=name SERVER_TYPE=c8g.2xlarge CLIENT_TYPE=c8g.4xlarge SECONDS_PER_RUN=10 scripts/aws-bench.sh
#   AWS_PROFILE=name RUST=0 scripts/aws-bench.sh      # without the Rust reference
#   AWS_PROFILE=name MODE=api scripts/aws-bench.sh    # the API benchmark
#   AWS_PROFILE=name MODE=asgi scripts/aws-bench.sh   # the ASGI bridge
#   AWS_PROFILE=name WORKER_COUNTS=1 MODE=asgi scripts/aws-bench.sh
#                                                     # only one worker
#
# MODE=api measures bench/api_server.mojo (mojo_http.api) against the same
# two endpoints written with axum and serde (bench/tools/rust-axum) and with
# FastAPI on uvicorn (bench/tools/fastapi-bench, uvloop and httptools):
# a GET with a path and a query input, and a POST of a JSON body validated
# into a model; both answer with a model as JSON.
#
# MODE=asgi serves bench/tools/fastapi-bench (FastAPI) on CPython from uv:
# uvicorn and Granian (N worker processes each); mojo-http's ASGI bridge on
# CPython 3.14, inline (HTTP on Python's thread: one process, or N of them)
# and, with one worker, with a worker thread of its own; and the bridge on
# free-threaded 3.14t (one event loop per worker); with MODE=api's loads.
#
# Everything it creates (a key pair, a security group, a placement group, two
# instances) is deleted when it ends, and the instances terminate themselves
# after 90 minutes whatever happens. The server's instance type must be of
# a platform the project's toolchain is pinned for (toolchain/dist.lock.json:
# x86-64 so far, so not the Graviton default until an ARM64 toolchain is
# built), and that archive must be on this machine (`pixi run
# toolchain-install` leaves this platform's in build/toolchain/dist): it is
# sent to the server, which builds with it. This is checked before anything
# is created. It needs the AWS CLI signed in (EC2 and SSM in the profile's
# region), Go (to cross-compile the load tools) and curl. The server builds
# HEAD, so commit what you want measured. (The toolchain steps were written
# on 2026-11-22 and have not been run on AWS yet.)
#
# Results: build/aws-bench/<time>/results.md, with each run's raw output.
# Server CPU per request comes from /proc/<pid>/stat. When every server tops
# out at the same rate, the load generator is the limit: use a bigger
# CLIENT_TYPE.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
: "${AWS_PROFILE:?set AWS_PROFILE to the profile to use}"
export AWS_PROFILE
SERVER_TYPE=${SERVER_TYPE:-c8g.2xlarge}
CLIENT_TYPE=${CLIENT_TYPE:-c8g.4xlarge}
DUR=${SECONDS_PER_RUN:-10}
RUST=${RUST:-1}
MODE=${MODE:-hello}
FASTAPI=${FASTAPI:-fastapi==0.162.0}
UVICORN=${UVICORN:-uvicorn[standard]==0.54.0}
GRANIAN=${GRANIAN:-granian==2.8.7}
PYTHON=${PYTHON:-3.14}
BODY='{"name":"pen","price":1.5,"tags":["office","blue"],"description":"a blue pen"}'
STAMP=$(date +%Y%m%d-%H%M%S)
NAME=mojo-http-bench-$STAMP
OUT=$ROOT/build/aws-bench/$STAMP
mkdir -p "$OUT"
COMMIT=$(git rev-parse --short HEAD)
[ -z "$(git status --porcelain --untracked-files=no)" ] || echo "note: uncommitted changes aren't measured; HEAD ($COMMIT) is"

arch() { aws ec2 describe-instance-types --instance-types "$1" --query 'InstanceTypes[0].ProcessorInfo.SupportedArchitectures[0]' --output text; }
goarch() { if [ "$1" = arm64 ]; then echo arm64; else echo amd64; fi; }
ami() { aws ssm get-parameter --name "/aws/service/canonical/ubuntu/server/24.04/stable/current/$(goarch "$1")/hvm/ebs-gp3/ami-id" --query Parameter.Value --output text; }
SARCH=$(arch "$SERVER_TYPE")
CARCH=$(arch "$CLIENT_TYPE")
# The compiler for the server's platform: the archive HEAD pins, from this
# machine. Without it there is nothing to build with, so nothing is started.
if [ "$SARCH" = arm64 ]; then TOOLCHAIN_PLATFORM=linux-aarch64; else TOOLCHAIN_PLATFORM=linux-64; fi
TOOLCHAIN_ARCHIVE=$(git show HEAD:toolchain/dist.lock.json |
    sed -n 's/^ *"archive": "\(mojo-http-toolchain-[^"]*-'"$TOOLCHAIN_PLATFORM"'\.tar\.xz\)",\{0,1\}$/\1/p' | head -1)
if [ -z "$TOOLCHAIN_ARCHIVE" ]; then
    echo "no toolchain is pinned for $TOOLCHAIN_PLATFORM ($SERVER_TYPE): pick a server type of a pinned platform (toolchain/dist.lock.json)"
    exit 1
fi
if [ ! -f "build/toolchain/dist/$TOOLCHAIN_ARCHIVE" ]; then
    echo "build/toolchain/dist/$TOOLCHAIN_ARCHIVE is not on this machine: fetch it (python3 toolchain/dist.py fetch, on a machine of that platform, or from the release)"
    exit 1
fi
vcpus() { aws ec2 describe-instance-types --instance-types "$1" --query 'InstanceTypes[0].VCpuInfo.DefaultVCpus' --output text; }
NEED=$(($(vcpus "$SERVER_TYPE") + $(vcpus "$CLIENT_TYPE")))
LIMIT=$(aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query 'Quota.Value' --output text 2>/dev/null | cut -d. -f1)
USED=$(aws ec2 describe-instances --filters Name=instance-state-name,Values=pending,running \
    --query 'Reservations[].Instances[].CpuOptions.[CoreCount, ThreadsPerCore]' --output text | awk '{ n += $1 * $2 } END { print n + 0 }')
if [ -n "$LIMIT" ] && [ $((USED + NEED)) -gt "$LIMIT" ]; then
    echo "the pair needs $NEED vCPUs; $USED of the account's $LIMIT standard vCPUs are in use."
    echo "Stop an instance, pick smaller types, or ask AWS for a higher quota (L-1216C47A)."
    exit 1
fi

# The Go reference server and the load tools, for each side's architecture.
GOOS=linux GOARCH=$(goarch "$SARCH") CGO_ENABLED=0 go build -C bench/tools -o "$OUT/httpserver" ./httpserver
for t in httpload h2load; do
    GOOS=linux GOARCH=$(goarch "$CARCH") CGO_ENABLED=0 go build -C bench/tools -o "$OUT/$t" "./$t"
done

IDS=""
SG=""
PG=0
cleanup() {
    set +e
    if [ -n "$IDS" ]; then
        # shellcheck disable=SC2086
        aws ec2 terminate-instances --instance-ids $IDS >/dev/null
        # shellcheck disable=SC2086
        aws ec2 wait instance-terminated --instance-ids $IDS
    fi
    # Both deletions can fail for a while after the instances are gone.
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
        [ -z "$SG" ] || aws ec2 delete-security-group --group-id "$SG" >/dev/null 2>&1 && SG=""
        [ "$PG" = 0 ] || aws ec2 delete-placement-group --group-name "$NAME" >/dev/null 2>&1 && PG=0
        [ -z "$SG" ] && [ "$PG" = 0 ] && break
        sleep 10
    done
    [ -z "$SG" ] || echo "!! security group $SG is left; delete it by hand"
    [ "$PG" = 0 ] || echo "!! placement group $NAME is left; delete it by hand"
    aws ec2 delete-key-pair --key-name "$NAME" >/dev/null
    echo "== cleaned up: instances terminated, $NAME's key, security group and placement group deleted"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

KEY=$OUT/key
ssh-keygen -q -t ed25519 -N "" -C "$NAME" -f "$KEY"
aws ec2 import-key-pair --key-name "$NAME" --public-key-material "fileb://$KEY.pub" >/dev/null
VPC=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
MYIP=$(curl -fsS https://checkip.amazonaws.com)/32
SG=$(aws ec2 create-security-group --group-name "$NAME" --description "mojo-http benchmark pair $STAMP" --vpc-id "$VPC" --query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id "$SG" --ip-permissions \
    "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=$MYIP}]" \
    "IpProtocol=-1,UserIdGroupPairs=[{GroupId=$SG}]" >/dev/null
aws ec2 create-placement-group --group-name "$NAME" --strategy cluster >/dev/null
PG=1
printf '#!/bin/sh\nshutdown -h +90\n' >"$OUT/user-data.sh"

launch() { # type arch role
    aws ec2 run-instances --image-id "$(ami "$2")" --instance-type "$1" --key-name "$NAME" \
        --security-group-ids "$SG" --placement "GroupName=$NAME" \
        --instance-initiated-shutdown-behavior terminate --user-data "file://$OUT/user-data.sh" \
        --block-device-mappings 'DeviceName=/dev/sda1,Ebs={VolumeSize=30,VolumeType=gp3,DeleteOnTermination=true}' \
        --metadata-options HttpTokens=required,HttpEndpoint=enabled \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME-$3},{Key=Project,Value=mojo-http},{Key=Temporary,Value=true}]" \
        --query 'Instances[0].InstanceId' --output text
}
SRV=$(launch "$SERVER_TYPE" "$SARCH" server)
IDS=$SRV
CLI=$(launch "$CLIENT_TYPE" "$CARCH" client)
IDS="$SRV $CLI"
# shellcheck disable=SC2086
aws ec2 wait instance-running --instance-ids $IDS
field() { aws ec2 describe-instances --instance-ids "$1" --query "Reservations[0].Instances[0].$2" --output text; }
SRV_PUB=$(field "$SRV" PublicIpAddress)
SRV_PRIV=$(field "$SRV" PrivateIpAddress)
CLI_PUB=$(field "$CLI" PublicIpAddress)
AZ=$(field "$SRV" Placement.AvailabilityZone)
echo "== $SERVER_TYPE server $SRV ($SRV_PUB), $CLIENT_TYPE client $CLI ($CLI_PUB), $AZ"

SSHO="-i $KEY -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$OUT/known_hosts -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ControlMaster=auto -o ControlPath=$OUT/cm-%h -o ControlPersist=900"
# shellcheck disable=SC2086
on_srv() { ssh $SSHO "ubuntu@$SRV_PUB" "$@"; }
# shellcheck disable=SC2086
on_cli() { ssh $SSHO "ubuntu@$CLI_PUB" "$@"; }
for h in "$SRV_PUB" "$CLI_PUB"; do
    i=0
    # shellcheck disable=SC2086
    until ssh $SSHO "ubuntu@$h" true 2>/dev/null; do
        i=$((i + 1))
        [ $i -gt 40 ] && { echo "no SSH to $h"; exit 1; }
        sleep 5
    done
done

echo "== building the server ($COMMIT) on $SERVER_TYPE"
git archive --format=tar HEAD | on_srv 'mkdir -p ~/mojo-http && tar -x -C ~/mojo-http'
on_srv "mkdir -p ~/mojo-http/build/toolchain/dist && cat > ~/mojo-http/build/toolchain/dist/$TOOLCHAIN_ARCHIVE" <"build/toolchain/dist/$TOOLCHAIN_ARCHIVE"
on_srv 'set -e
    sudo DEBIAN_FRONTEND=noninteractive apt-get -qq update >/dev/null
    sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y build-essential >/dev/null 2>&1
    curl -fsSL https://pixi.sh/install.sh | PIXI_VERSION=v0.62.2 bash >/dev/null 2>&1
    cd ~/mojo-http && ~/.pixi/bin/pixi install --locked >/dev/null 2>&1
    ~/.pixi/bin/pixi run -q toolchain-install >build/toolchain-install.log 2>&1 || { tail -5 build/toolchain-install.log; exit 1; }
    ~/.pixi/bin/pixi run -q build-examples >/dev/null 2>&1 && test -x build/hello_server
    ~/.pixi/bin/pixi run -q mojo build -I . bench/api_server.mojo -o build/api_bench >/dev/null 2>&1 && test -x build/api_bench'
on_srv 'cat > ~/httpserver && chmod +x ~/httpserver' <"$OUT/httpserver"
CRATE=rust-hyper
[ "$MODE" = api ] && CRATE=rust-axum
[ "$MODE" = asgi ] && RUST=0
if [ "$RUST" = 1 ]; then
    # The crate, from its Cargo.lock, for the server's own CPU (Mojo also
    # builds for the host CPU by default).
    echo "== building the Rust reference ($CRATE) on $SERVER_TYPE"
    COPYFILE_DISABLE=1 tar --no-mac-metadata -C bench/tools -cf - $CRATE/Cargo.toml $CRATE/Cargo.lock $CRATE/src |
        on_srv 'tar -x -C ~ 2>/dev/null'
    on_srv "set -e
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal >/dev/null 2>&1
        cd ~/$CRATE && RUSTFLAGS='-C target-cpu=native' ~/.cargo/bin/cargo build --release --locked --quiet
        test -x target/release/$CRATE"
fi
if [ "$MODE" = api ] || [ "$MODE" = asgi ]; then
    echo "== installing FastAPI on $SERVER_TYPE"
    on_srv "set -e
        curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1
        ~/.local/bin/uv venv -q --python $PYTHON ~/fastapi-venv
        ~/.local/bin/uv pip install -q --python ~/fastapi-venv/bin/python '$FASTAPI' '$UVICORN' '$GRANIAN'
        ~/fastapi-venv/bin/python -c 'import fastapi, uvloop, httptools, granian'"
fi
if [ "$MODE" = asgi ]; then
    # The bridge's CPythons: FastAPI and uvloop installed for each, and the
    # path of each one's libpython.
    echo "== installing CPython $PYTHON and ${PYTHON}t for the bridge"
    on_srv "set -e
        for v in $PYTHON ${PYTHON}t; do
            ~/.local/bin/uv python install -q \$v
            py=\$(~/.local/bin/uv python find \$v)
            ~/.local/bin/uv pip install -q --target ~/site-\$v --python \$py '$FASTAPI' uvloop
            \$py -c 'import os, sysconfig; print(os.path.join(sysconfig.get_config_var(\"LIBDIR\"), \"libpython\" + sysconfig.get_config_var(\"LDVERSION\") + \".so\"))' > ~/lib-\$v
            test -f \$(cat ~/lib-\$v)
        done"
fi
for t in httpload h2load; do
    on_cli "cat > ~/$t && chmod +x ~/$t" <"$OUT/$t"
done
NSRV=$(on_srv nproc)
{
    echo "# HTTP benchmark on AWS, $STAMP"
    echo
    echo "- commit \`$COMMIT\`; $DUR s per run; $AZ, one cluster placement group, private network"
    echo "- server: $SERVER_TYPE, $NSRV vCPUs, $(on_srv "lscpu | sed -n 's/^Model name: *//p' | head -1"), $(on_srv 'uname -r')"
    echo "- client: $CLIENT_TYPE, $(on_cli nproc) vCPUs, \`httpload\` / \`h2load\` (bench/tools)"
    echo "- mojo-http: Mojo $(pixi run -q mojo --version 2>/dev/null | awk '{print $2}'); Go reference: $(go version | awk '{print $3}') \`net/http\`"
    if [ "$MODE" = asgi ]; then
        echo "- ASGI benchmark: \`bench/tools/fastapi-bench\` (FastAPI, \`async def\` endpoints); POST body \`$BODY\`"
        echo "- uvicorn: $(on_srv "~/fastapi-venv/bin/python -c 'import sys, fastapi, pydantic, uvicorn, uvloop; print(\"CPython\", sys.version.split()[0] + \", FastAPI\", fastapi.__version__ + \", Pydantic\", pydantic.__version__ + \", uvicorn\", uvicorn.__version__, \"with uvloop\", uvloop.__version__)'"), no access log; N workers = N processes"
        echo "- Granian: $(on_srv "~/fastapi-venv/bin/python -c 'import granian; print(granian.__version__)'"), \`--interface asgi --loop uvloop\`, no access log; N workers = N processes"
        echo "- bridge: \`examples/asgi_server.mojo\` on $(on_srv "\$(~/.local/bin/uv python find $PYTHON) -VV | head -1") (one event loop) and $(on_srv "\$(~/.local/bin/uv python find ${PYTHON}t) -VV | head -1") (one event loop per worker), uvloop"
    elif [ "$MODE" = api ]; then
        lock=bench/tools/rust-axum/Cargo.lock
        ver() { grep -A1 "^name = \"$1\"\$" $lock | sed -n 's/version = "\(.*\)"/\1/p'; }
        echo "- API benchmark: \`bench/api_server.mojo\` and its equivalents; POST body \`$BODY\`"
        echo "- Rust: axum $(ver axum), serde_json $(ver serde_json), tokio $(ver tokio), $(on_srv '~/.cargo/bin/rustc --version' | awk '{print $1, $2}'), target-cpu=native; 1 worker = current-thread runtime"
        echo "- Python: $(on_srv "~/fastapi-venv/bin/python -c 'import sys, fastapi, pydantic, uvicorn, uvloop; print(\"CPython\", sys.version.split()[0] + \", FastAPI\", fastapi.__version__ + \", Pydantic\", pydantic.__version__ + \", uvicorn\", uvicorn.__version__, \"with uvloop\", uvloop.__version__)'"), \`async def\` endpoints, no access log; N workers = N processes"
    elif [ "$RUST" = 1 ]; then
        echo "- Rust reference: hyper $(grep -A1 '^name = "hyper"$' bench/tools/rust-hyper/Cargo.lock | sed -n 's/version = "\(.*\)"/\1/p'), tokio $(grep -A1 '^name = "tokio"$' bench/tools/rust-hyper/Cargo.lock | sed -n 's/version = "\(.*\)"/\1/p'), $(on_srv '~/.cargo/bin/rustc --version' | awk '{print $1, $2}'), target-cpu=native; 1 worker = current-thread runtime"
    fi
    echo "- server CPU per request from /proc/<pid>/stat (user + system)"
    echo
    echo "| Server | Load | req/s | p99 | server CPU per request (us) | errors |"
    echo "|---|---|---|---|---|---|"
} >"$OUT/results.md"

# CPU of a process and its children (uvicorn's workers are processes).
ticks() { on_srv "for p in $1 \$(pgrep -P $1); do awk '{print \$14 + \$15}' /proc/\$p/stat; done | awk '{ t += \$1 } END { print t + 0 }'"; }
run() { # server-label start-command port load-label load-command...
    slabel=$1; start=$2; port=$3; llabel=$4; shift 4
    # Its own process group (setsid execs, as a background job isn't a
    # group leader), so the kill below reaches worker processes too.
    pid=$(on_srv "nohup setsid $start > /dev/null 2>&1 & echo \$!")
    # Until the port answers, and a little longer for worker processes.
    on_srv "for i in \$(seq 1 100); do (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null && break; sleep 0.1; done"
    sleep 2
    t0=$(ticks "$pid")
    out=$(on_cli "$* -addr $SRV_PRIV:$port -d ${DUR}s" 2>&1 || true)
    t1=$(ticks "$pid")
    # The ASGI bridge's server processes have their own groups (the
    # supervisor passes the SIGTERM on), and Granian's workers may outlive
    # the second: whatever is left goes after.
    on_srv "kill -- -$pid; sleep 1; kill -9 -- -$pid 2>/dev/null; pkill -9 -f '[a]sgi_server|[g]ranian' 2>/dev/null; true"
    rps=$(echo "$out" | sed -n 's/^throughput: \([0-9]*\) req\/s.*/\1/p')
    n=$(echo "$out" | grep -o 'requests=[0-9]*' | head -1 | cut -d= -f2)
    p99=$(echo "$out" | grep -o 'p99=[^ ]*' | head -1 | cut -d= -f2)
    errs=$(echo "$out" | grep -o 'errors=[0-9]*' | head -1 | cut -d= -f2)
    us=$(awk -v t="$((t1 - t0))" -v n="${n:-0}" 'BEGIN { if (n > 0) printf "%.2f", t * 10000 / n; else print "-" }')
    printf '| %s | %s | %s | %s | %s | %s |\n' "$slabel" "$llabel" "${rps:--}" "${p99:--}" "$us" "${errs:--}" | tee -a "$OUT/results.md"
    echo "$out" >"$OUT/raw-$(echo "$slabel-$llabel" | tr -c 'A-Za-z0-9\n' '_').txt"
}
for w in $(printf '%s\n' ${WORKER_COUNTS:-1 4 $NSRV} | sort -nu); do
    if [ "$MODE" = asgi ]; then
        variants="uvicorn granian bridge bridge-thread bridge-ft"
        [ "$w" -gt 1 ] && variants="uvicorn granian bridge-procs bridge-ft"
        for s in $variants; do
            if [ $s = uvicorn ]; then
                label="uvicorn, $w worker(s)"
                start="~/fastapi-venv/bin/uvicorn --app-dir ~/mojo-http/bench/tools/fastapi-bench app:app --host 0.0.0.0 --port 8050 --workers $w --no-access-log --log-level warning"
                port=8050
            elif [ $s = granian ]; then
                label="Granian, $w worker(s)"
                start="~/fastapi-venv/bin/granian --interface asgi --host 0.0.0.0 --port 8070 --workers $w --loop uvloop --no-access-log --log-level warning --working-dir \$HOME/mojo-http/bench/tools/fastapi-bench app:app"
                port=8070
            elif [ $s = bridge-procs ]; then
                v=$PYTHON
                label="mojo-http bridge (inline), CPython $v, $w processes"
                start="env MOJO_PYTHON_LIBRARY=\$(cat ~/lib-$v) PYTHONPATH=\$HOME/site-$v ~/mojo-http/build/asgi_server app:app 8030 1 \$HOME/mojo-http/bench/tools/fastapi-bench $w"
                port=8030
            elif [ $s = bridge-thread ]; then
                v=$PYTHON
                label="mojo-http bridge (worker thread), CPython $v"
                start="env ASGI_INLINE=0 MOJO_PYTHON_LIBRARY=\$(cat ~/lib-$v) PYTHONPATH=\$HOME/site-$v ~/mojo-http/build/asgi_server app:app 8030 1 \$HOME/mojo-http/bench/tools/fastapi-bench"
                port=8030
            else
                v=$PYTHON
                mode="inline"
                if [ $s = bridge-ft ]; then
                    v=${PYTHON}t
                    [ "$w" -gt 1 ] && mode="$w loops"
                fi
                label="mojo-http bridge ($mode), CPython $v"
                start="env MOJO_PYTHON_LIBRARY=\$(cat ~/lib-$v) PYTHONPATH=\$HOME/site-$v ~/mojo-http/build/asgi_server app:app 8030 $w \$HOME/mojo-http/bench/tools/fastapi-bench"
                port=8030
            fi
            run "$label" "$start" $port "GET /items/{id}?q, 64 conns" "./httpload -c 64 -path '/items/42?q=hello'"
            run "$label" "$start" $port "GET /items/{id}?q, 256 conns" "./httpload -c 256 -path '/items/42?q=hello'"
            run "$label" "$start" $port "POST /items, 64 conns" "./httpload -c 64 -path /items -body '$BODY'"
            run "$label" "$start" $port "POST /items, 256 conns" "./httpload -c 256 -path /items -body '$BODY'"
        done
        continue
    fi
    if [ "$MODE" = api ]; then
        servers="mojo python"
        [ "$RUST" = 1 ] && servers="mojo rust python"
        for s in $servers; do
            if [ $s = mojo ]; then
                label="mojo_http.api, $w worker(s)"
                start="~/mojo-http/build/api_bench 8060 $w"
                port=8060
            elif [ $s = rust ]; then
                label="axum, $w worker(s)"
                start="~/rust-axum/target/release/rust-axum 8040 $w"
                port=8040
            else
                label="FastAPI, $w worker(s)"
                start="~/fastapi-venv/bin/uvicorn --app-dir ~/mojo-http/bench/tools/fastapi-bench app:app --host 0.0.0.0 --port 8050 --workers $w --no-access-log --log-level warning"
                port=8050
            fi
            run "$label" "$start" $port "GET /items/{id}?q, 64 conns" "./httpload -c 64 -path '/items/42?q=hello'"
            run "$label" "$start" $port "GET /items/{id}?q, 256 conns" "./httpload -c 256 -path '/items/42?q=hello'"
            run "$label" "$start" $port "POST /items, 64 conns" "./httpload -c 64 -path /items -body '$BODY'"
            run "$label" "$start" $port "POST /items, 256 conns" "./httpload -c 256 -path /items -body '$BODY'"
        done
        continue
    fi
    servers="mojo go"
    [ "$RUST" = 1 ] && servers="mojo rust go"
    for s in $servers; do
        if [ $s = mojo ]; then
            label="mojo-http, $w worker(s)"
            start="~/mojo-http/build/hello_server 8080 $w"
            port=8080
        elif [ $s = rust ]; then
            label="Rust hyper, $w worker(s)"
            start="~/rust-hyper/target/release/rust-hyper 8070 $w"
            port=8070
        else
            label="Go net/http, GOMAXPROCS=$w"
            start="env GOMAXPROCS=$w ~/httpserver 8090"
            port=8090
        fi
        run "$label" "$start" $port "HTTP/1.1, 64 conns" ./httpload -c 64
        run "$label" "$start" $port "HTTP/1.1, 256 conns" ./httpload -c 256
        run "$label" "$start" $port "HTTP/1.1, 64 conns, pipelined x8" ./httpload -c 64 -p 8
        run "$label" "$start" $port "h2c, 64 conns x 10 streams" ./h2load -c 64 -m 10
    done
done
echo "== results: $OUT/results.md"
