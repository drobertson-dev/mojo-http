# lowrate_sum.py PROFILE[,PROFILE] FW[,FW]: lowrate.sh's results as a line a framework, for one request: the
# container's own instructions, cycles and cache misses (application and kernel apart), context switches and
# system calls. "window" is the cgroup's CPU time while perf was attached, and it reads three times the run's
# own figure at 10,000 requests a second, though the cycles counted agree with the run's (probably perf's work
# at each switch into the cgroup, which its counters don't see). The run's own cpu/req is the figure to
# compare; the counters say where it goes.
import re, sys, os
X86={0:"read",1:"write",7:"poll",17:"pread64",20:"writev",23:"select",35:"nanosleep",44:"sendto",45:"recvfrom",46:"sendmsg",47:"recvmsg",202:"futex",230:"clock_nanosleep",232:"epoll_wait",233:"epoll_ctl",281:"epoll_pwait",426:"io_uring_enter",441:"epoll_pwait2",228:"clock_gettime",24:"sched_yield",14:"rt_sigprocmask",3:"close",288:"accept4"}
ARM={63:"read",64:"write",66:"writev",73:"ppoll",98:"futex",101:"nanosleep",113:"clock_gettime",115:"clock_nanosleep",124:"sched_yield",21:"epoll_ctl",22:"epoll_pwait",57:"close",206:"sendto",207:"recvfrom",211:"sendmsg",212:"recvmsg",242:"accept4",426:"io_uring_enter",441:"epoll_pwait2"}
names=ARM if os.uname().machine in ("aarch64","arm64") else X86
D=os.path.expanduser("~/low")
for p in sys.argv[1].split(","):
    for fw in sys.argv[2].split(","):
        b="%s/%s-%s"%(D,fw,p)
        try:
            rate=float(re.search(r"Best: (\d+)",open(b+".rates.txt").read()).group(1))
        except Exception as e:
            print(fw,p,"no rate"); continue
        n=rate*4
        st={}
        for l in open(b+".stat.txt"):
            f=l.strip().split(",")
            if len(f)>3 and f[0].replace(".","").isdigit(): st[f[2]]=st.get(f[2],0)+float(f[0])
        cpu=int(open(b+".cpu.txt").read().split("=")[1])
        sysc={}; sw=0
        for l in open(b+".bpf.txt"):
            m=re.match(r"@sys\[(\d+)\]: (\d+)",l)
            if m: sysc[int(m.group(1))]=int(m.group(2))
            m=re.match(r"@switch_out: (\d+)",l)
            if m: sw=int(m.group(1))
        top=sorted(sysc.items(),key=lambda x:-x[1])[:5]
        fr=re.search(r"cpu/req ([\d.]+)us",open(b+".rates.txt").read())
        print("%-19s %-11s cpu/req %s us (window %.2f) | instr u %6.0f k %6.0f | cycles u %6.0f k %6.0f | misses u %5.1f k %5.1f | switches %.2f migr %.3f | syscalls %.2f: %s"%(fw,p,fr.group(1) if fr else "?",cpu/n,st.get("instructions:u",0)/n,st.get("instructions:k",0)/n,st.get("cycles:u",0)/n,st.get("cycles:k",0)/n,st.get("cache-misses:u",0)/n,st.get("cache-misses:k",0)/n,st.get("context-switches",0)/n,st.get("cpu-migrations",0)/n,sum(sysc.values())/n," ".join("%s %.2f"%(names.get(k,str(k)),v/n) for k,v in top)))
