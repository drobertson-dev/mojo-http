<script setup>
import {
  Activity,
  AppWindow,
  ArrowRight,
  Boxes,
  Braces,
  Cable,
  CircleCheck,
  CircleOff,
  CodeXml,
  Cpu,
  FileCode,
  FileText,
  Folder,
  Globe,
  Layers,
  Network,
  Package,
  RefreshCw,
  Route,
  Server,
  ShieldCheck,
  Waypoints,
} from '@lucide/vue'

const { figure } = defineProps({ figure: { type: String, required: true } })
const selected = ref(0)
function choice(label, stops, caption, icons) {
  return { label, stops, caption, icons }
}
const steps = {
  request: {
    title: 'Inside one worker',
    icons: [Cable, Route, CodeXml],
    choices: [
      choice(
        'HTTP/1.1',
        ['TCP', 'HTTP/1.1', 'Handler'],
        'The worker reads the request and matches its method and path.',
      ),
      choice(
        'HTTP/2',
        ['TCP', 'HTTP/2', 'Handler'],
        'Streams share a connection. Each request reaches its own handler call.',
      ),
      choice(
        'HTTP/3',
        ['UDP', 'QUIC + HTTP/3', 'Handler'],
        'QUIC carries the streams. The handler still receives a Request and a Response.',
      ),
    ],
  },
  executor: {
    title: 'A single I/O operation',
    icons: [Cpu, RefreshCw, CircleCheck],
    choices: [
      choice(
        'Ready',
        ['Attempt', 'Ready', 'Continue'],
        'When the operation finishes immediately, the task can continue on its worker.',
      ),
      choice(
        'Waiting',
        ['Attempt', 'Suspend', 'Resume'],
        'When the operation would block, the worker registers a wait. It can run another task until the first is ready to retry.',
      ),
    ],
  },
  sockets: {
    title: 'Opening a WebSocket',
    icons: [Globe, Waypoints, Cable],
    choices: [
      choice(
        'HTTP/1.1',
        ['Upgrade', '101', 'Connection'],
        'An accepted upgrade switches the connection to the WebSocket protocol.',
      ),
      choice(
        'HTTP/2 or 3',
        ['CONNECT', '200', 'Stream'],
        'An extended CONNECT opens a WebSocket on one stream. The other streams can carry HTTP requests.',
      ),
    ],
  },
  hooks: {
    title: 'Middleware order',
    icons: [Layers, Layers, CodeXml],
    choices: [
      choice(
        'Request',
        ['First added', 'Last added', 'Handler'],
        'The before hooks run in registration order. A hook can answer the request early.',
      ),
      choice(
        'Response',
        ['Handler', 'Last added', 'First added'],
        'Both on_head and after run in reverse order. Each hook runs at a different point in the response.',
        [CodeXml, Layers, Layers],
      ),
    ],
  },
  outgoing: {
    title: 'A new HTTPS connection',
    icons: [Globe, ShieldCheck, FileText],
    choices: [
      choice(
        null,
        ['Resolve host', 'Verify TLS', 'Send request'],
        'The client resolves the hostname and connects. It verifies the server before writing the request.',
      ),
    ],
  },
  routes: {
    title: 'Match a route',
    icons: [Globe, Route, FileText],
    choices: [
      choice(
        '/hello/Mojo',
        ['GET', 'hello', 'Hello, Mojo!'],
        'The handler reads the name from the path and sends a single response.',
      ),
      choice(
        '/ticks',
        ['GET', 'ticks', '3 lines'],
        'The handler sends tick 0 immediately, then waits 500 ms between lines.',
      ),
    ],
  },
  validation: {
    title: 'Try an item ID',
    icons: [Globe, Braces, CircleCheck],
    choices: [
      choice(
        '1',
        ['/items/1', 'handle', '200 OK'],
        'The path contains an integer and item 1 exists.',
      ),
      choice(
        '2',
        ['/items/2', 'handle', '404'],
        'The integer is valid. The handler raises HTTPException because item 2 is missing.',
        [Globe, Braces, CircleOff],
      ),
      choice(
        'pen',
        ['/items/pen', 'Path[Int]', '422'],
        'Validation stops this request before the handler runs.',
        [Globe, Braces, CircleOff],
      ),
    ],
  },
  reuse: {
    title: 'Connection reuse',
    icons: [AppWindow, Cable, Server],
    choices: [
      choice(
        'First call',
        ['Worker', 'Connect', 'Upstream'],
        'The client opens a connection. The example reports reused = false.',
      ),
      choice(
        'Next call',
        ['Worker', 'Reuse', 'Upstream'],
        'Call again while the connection is idle in the pool. The example reports reused = true.',
        [AppWindow, RefreshCw, Server],
      ),
    ],
  },
  contract: {
    title: 'Portable imports',
    icons: [AppWindow, Layers, Boxes],
    choices: [
      choice(
        null,
        ['Your app', 'http_app', 'mojo_http'],
        'Import the public types from http_app to keep your handlers independent of server internals.',
      ),
    ],
  },
  files: {
    title: 'From URL to file',
    icons: [Globe, Folder, FileCode],
    choices: [
      choice(
        'Home',
        ['/', 'public/', 'index.html'],
        'The root URL serves .output/public/index.html.',
      ),
      choice(
        'Nested page',
        ['/docs/…', 'getting-started/', 'index.html'],
        'A direct visit to /docs/getting-started reads .output/public/docs/getting-started/index.html.',
      ),
    ],
  },
  template: {
    title: 'Rendering a title',
    icons: [Braces, CodeXml, AppWindow],
    choices: [
      choice(
        null,
        ['Page.title', '{{ title }}', '<h1>'],
        'The renderer escapes & as &amp; in HTML. The browser displays “Docs & examples”.',
      ),
    ],
  },
  proxy: {
    title: 'Behind a reverse proxy',
    icons: [Globe, ShieldCheck, Server],
    choices: [
      choice(
        null,
        ['Client', 'Proxy', 'Mojo HTTP'],
        'If the proxy sets the Date header, the application can omit it.',
      ),
    ],
  },
  build: {
    title: 'Build from source',
    icons: [Package, Cpu, FileCode],
    choices: [
      choice(
        null,
        ['Pixi', 'Toolchain', 'Executable'],
        'Pixi installs the dependencies. The pinned compiler builds the server for your host.',
      ),
    ],
  },
}
const flow = computed(() => steps[figure])
const step = computed(() => flow.value?.choices[selected.value])
const protocols = [
  ['HTTP/1.1', 'TCP', 'Request by request', '#http11-rfc-9112'],
  ['HTTP/2', 'TCP', 'Multiple streams', '#http2-rfc-9113'],
  ['HTTP/3', 'QUIC over UDP', 'Multiple streams', '#http3-rfc-9114-and-qpack-rfc-9204'],
]
</script>

<template>
  <figure v-if="figure === 'workers'" class="visual">
    <div class="figure-head">
      <strong>Four workers</strong>
      <div class="switch" role="group" aria-label="Worker mode">
        <button
          v-for="(label, i) in ['Process', 'Thread']"
          :key="label"
          :aria-pressed="selected === i"
          @click="selected = i"
        >
          {{ label }}
        </button>
      </div>
    </div>
    <div class="canvas workers" aria-live="polite">
      <code>--workers 4 --worker-mode {{ selected ? 'thread' : 'process' }}</code>
      <svg aria-hidden="true" viewBox="0 0 400 34" preserveAspectRatio="none">
        <path
          :d="
            selected
              ? 'M200 0V34'
              : 'M200 0V6Q200 15 191 15H60Q50 15 50 25V34 M200 6Q200 15 209 15H340Q350 15 350 25V34 M160 15Q150 15 150 25V34 M240 15Q250 15 250 25V34'
          "
        />
      </svg>
      <div class="boxes" :class="{ shared: selected }">
        <div v-for="i in selected ? 1 : 4" :key="i" class="box">
          <span>{{ selected ? 'Shared interpreter' : 'Python ' + i }}</span>
          <div class="loops">
            <span v-for="j in selected ? 4 : 1" :key="j"
              ><RefreshCw :size="15" />Loop {{ selected ? j : i }}</span
            >
          </div>
        </div>
      </div>
    </div>
    <figcaption aria-live="polite">
      {{
        selected
          ? 'Four threads share one free-threaded CPython interpreter. Each thread runs its own event loop.'
          : 'Each of the four processes runs its own Python interpreter and copy of the app.'
      }}
    </figcaption>
  </figure>
  <figure v-else-if="figure === 'transport'" class="visual">
    <div class="figure-head"><strong>HTTP transports</strong><Network :size="18" /></div>
    <div class="matrix">
      <a v-for="[protocol, transport, style, anchor] in protocols" :key="protocol" :href="anchor">
        <b>{{ protocol }}</b>
        <span>{{ transport }}</span>
        <span>{{ style }}</span>
        <ArrowRight :size="15" />
      </a>
    </div>
  </figure>
  <figure v-else-if="figure === 'inline'" class="visual">
    <div class="figure-head"><strong>FastAPI GET on one core</strong><Activity :size="18" /></div>
    <div class="bars">
      <MetricBars
        highlight="Inline"
        :rows="[
          { label: 'Worker thread', value: 10700, display: '10.7k req/s' },
          { label: 'Inline', value: 16300, display: '16.3k req/s' },
        ]"
      />
    </div>
    <figcaption>
      The inline bridge runs HTTP on the Python event loop’s thread. Both measurements used one
      Graviton core with the client on three other cores.
    </figcaption>
  </figure>
  <figure v-else class="visual">
    <div class="figure-head">
      <strong>{{ flow.title }}</strong>
      <div v-if="flow.choices.length > 1" role="group" :aria-label="flow.title" class="switch">
        <button
          v-for="(option, i) in flow.choices"
          :key="option.label"
          :aria-pressed="selected === i"
          @click="selected = i"
        >
          {{ option.label }}
        </button>
      </div>
      <Waypoints v-else :size="18" />
    </div>
    <div class="canvas path" :key="selected" aria-hidden="true">
      <div v-for="(icon, i) in step.icons || flow.icons" :key="i" class="station">
        <span class="port"><component :is="icon" :size="22" /></span>
        <code>{{ step.stops[i] }}</code>
      </div>
    </div>
    <figcaption aria-live="polite">
      <span class="sr-only">{{ step.stops.join(' → ') }}. </span>{{ step.caption }}
    </figcaption>
  </figure>
</template>

<style scoped>
.visual {
  border-radius: 12px;
  background: #131313;
  border: 1px solid #363636;
  margin: 26px 0 34px;
  overflow: hidden;
  container-type: inline-size;
}
.bars {
  padding: 22px 16px;
}
.figure-head,
.canvas,
.box,
.loops,
.loops span,
.station,
.matrix a {
  display: flex;
  align-items: center;
}
.figure-head {
  padding: 11px 17px;
  min-height: 51px;
  gap: 12px;
  flex-wrap: wrap;
  justify-content: space-between;
  border-bottom: 1px solid #303030;
  color: var(--gold);
}
.figure-head strong {
  font-weight: 530;
  letter-spacing: -0.02em;
  color: var(--ink);
}
.switch {
  padding: 3px;
  border: 1px solid #353535;
}
.switch button {
  padding: 4px 10px;
  font-size: 12px;
}
.canvas {
  padding: 25px 14px 21px;
  background:
    radial-gradient(#ffffff13 0.75px, transparent 1px) center / 14px 14px,
    #111;
  text-align: center;
  font: 13px/1.5 var(--mono);
}
.station {
  flex: 1;
  min-width: 0;
  flex-direction: column;
  gap: 11px;
  position: relative;
  overflow-wrap: anywhere;
}
.port {
  display: grid;
  place-items: center;
  color: #dadada;
  background: linear-gradient(#262626, #181818);
  border: 1px solid #484848;
  border-radius: 13px;
  width: 50px;
  height: 50px;
  box-shadow:
    inset 0 1px 0 #ffffff12,
    0 5px 16px #0004;
}
.station:last-child .port {
  color: var(--gold);
  border-color: #85714b;
}
.station:not(:last-child)::before,
.station:not(:last-child)::after {
  content: '';
  position: absolute;
  top: 25px;
  left: calc(50% + 25px);
  height: 1px;
  width: calc(100% - 50px);
  background: #806e4b;
}
.station:not(:last-child)::after {
  height: 5px;
  width: 5px;
  top: 23px;
  border-radius: 50%;
  background: #f5d898;
  box-shadow: 0 0 8px #f3cc7c90;
  left: calc(100% - 2.5px);
}
@media (prefers-reduced-motion: no-preference) {
  .station:not(:last-child)::after {
    animation: pass 0.85s ease-in-out backwards;
  }
  .station:nth-child(2)::after {
    animation-delay: 0.8s;
  }
  @keyframes pass {
    from {
      left: calc(50% + 25px);
      opacity: 0;
    }
    70% {
      left: calc(150% - 30px);
      opacity: 1;
    }
    90% {
      left: calc(150% - 30px);
      opacity: 0;
    }
  }
}
.workers {
  flex-direction: column;
}
.workers > code {
  color: var(--gold);
  overflow-wrap: anywhere;
}
.workers > svg {
  width: 100%;
  height: 34px;
  fill: none;
  stroke: #bb985d;
  stroke-width: 1.1;
}
.workers > svg path {
  vector-effect: non-scaling-stroke;
}
.boxes,
.loops {
  width: 100%;
}
.boxes {
  display: grid;
  grid-template-columns: repeat(4, 1fr);
  gap: 8px;
}
.box {
  flex-direction: column;
  padding: 11px 0;
  gap: 12px;
  border: 1px solid #474747;
  border-radius: 8px;
  background: #1c1c1c;
  font-size: 12px;
}
.shared .box {
  grid-column: 1/-1;
  border-color: #786242;
}
.loops span {
  flex: 1;
  flex-direction: column;
  gap: 6px;
  font-size: 11px;
  color: var(--gold);
}
figcaption {
  border-top: 1px solid #303030;
  padding: 12px 17px;
  font-size: 13px;
  color: #c5c5c5;
  overflow-wrap: anywhere;
}
.matrix a {
  padding: 15px 17px;
  gap: 8px;
  font-size: 13px;
  color: var(--sub);
}
.matrix a + a {
  border-top: 1px solid var(--hair);
}
.matrix a:hover {
  background: #1d1d1d;
  color: var(--ink);
}
.matrix b {
  font: 500 13px var(--mono);
  color: var(--gold);
  width: 23%;
}
.matrix span:nth-child(2) {
  width: 27%;
}
.matrix svg {
  margin-left: auto;
  color: var(--gold);
}
.sr-only {
  position: absolute;
  clip-path: inset(50%);
  width: 1px;
  height: 1px;
  overflow: hidden;
}
@container (max-width:450px) {
  .canvas {
    font-size: 11px;
    padding: 22px 7px 18px;
  }
  .figure-head,
  figcaption {
    padding-inline: 12px;
  }
  .boxes {
    gap: 4px;
  }
  .box,
  .loops span {
    font-size: 10px;
  }
  .matrix a {
    display: grid;
    grid-template-columns: 1fr auto;
    gap: 4px;
  }
  .matrix b,
  .matrix span:nth-child(2) {
    width: auto;
  }
  .matrix span:nth-child(3) {
    grid-column: 1/3;
  }
  .matrix svg {
    display: none;
  }
}
</style>
