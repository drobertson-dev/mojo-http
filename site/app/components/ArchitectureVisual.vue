<script setup>
import { ArrowRight, RotateCcw, Database, Layers, Cpu, Network } from '@lucide/vue'
const { figure } = defineProps({ figure: { type: String, required: true } })
const selected = ref(0)
const delayed = ref(false)
const protocols = [
  {
    name: 'HTTP/1.1',
    transport: 'TCP',
    a: 'Request 1',
    delay:
      'Piece 1 arrives late. The browser must finish reading the first response before it can deliver the greeting on this connection.',
    b: 'Request 2',
    note: 'Even with HTTP/1.1 pipelining, the server sends responses in request order. The greeting waits for all five pieces.',
  },
  {
    name: 'HTTP/2',
    transport: 'TCP',
    a: 'Stream 1',
    delay:
      'TCP delivers bytes in order. Here the greeting follows piece 1 in the byte stream, so the delay on stream 1 holds up stream 3 too.',
    b: 'Stream 3',
    note: 'HTTP/2 interleaves frames. The greeting can finish on stream 3 while stream 1 is still open. Both use the same TCP connection.',
  },
  {
    name: 'HTTP/3',
    transport: 'QUIC over UDP',
    a: 'Stream 0',
    delay:
      'A QUIC packet carrying only piece 1 arrives late. Stream 0 waits, but the browser can deliver the greeting on stream 4 as soon as it arrives.',
    b: 'Stream 4',
    note: 'QUIC delivers each stream in order. Stream 4 can finish while stream 0 is still receiving pieces.',
  },
]
const protocol = computed(() => protocols[selected.value])
const layers = [
  {
    name: 'Typed API',
    modules: [
      'Your route',
      'mojo_http.api',
      'mojo_http.http',
      'mojo_http.net',
      'mojo_http.runtime',
    ],
    detail:
      'The API layer validates inputs and serializes the result. The HTTP layer handles the request and response.',
  },
  {
    name: 'Python ASGI',
    modules: [
      'Python app',
      'mojo_http.asgi',
      'mojo_http.http',
      'mojo_http.net',
      'mojo_http.runtime',
    ],
    detail:
      'The bridge exchanges ASGI events with your Python app. In inline mode, the Python event loop also drives the Mojo HTTP executor on the same thread.',
  },
  {
    name: 'TCP only',
    modules: ['Your handler', 'mojo_http.net', 'mojo_http.runtime'],
    detail:
      'The echo server uses the runtime and network packages directly. A TCP application can skip HTTP and routing.',
  },
]
const layer = computed(() => layers[selected.value])
const tasks = [
  {
    where: [0, 1],
    action: 'Try the read',
    text: 'Task A runs on the worker. Task B is ready to answer a different connection.',
  },
  {
    where: [2, 0],
    action: 'Finish B',
    text: 'The socket has no bytes yet. A registers a wait and suspends. B can now run on this worker.',
  },
  {
    where: [2, 3],
    action: 'Deliver bytes',
    text: 'B has sent its response. With no ready tasks, the executor can block in the I/O poller.',
  },
  {
    where: [1, 3],
    action: 'Resume A',
    text: 'The poller reports readable data. The executor puts A back on the ready queue.',
  },
  {
    where: [0, 3],
    action: 'Finish A',
    text: 'The worker resumes A, which can now read the available bytes.',
  },
  {
    where: [3, 3],
    action: 'Start over',
    text: 'Both tasks have finished. Only one task ran at a time on the worker.',
  },
]
const task = computed(() => tasks[selected.value])
const pool = [
  {
    owner: 1,
    action: 'Receive on A',
    text: 'Two connections are idle. The highlighted buffer is available in this worker’s pool.',
  },
  {
    owner: 0,
    action: 'Finish A',
    text: 'Bytes arrive on connection A. It borrows a buffer of the right size from the pool.',
  },
  {
    owner: 1,
    action: 'Receive on B',
    text: 'A has consumed all the bytes. It returns its empty buffer before waiting again.',
  },
  {
    owner: 2,
    action: 'Finish B',
    text: 'B needs the same buffer size. The worker reuses the most recently returned buffer.',
  },
]
const buffer = computed(() => pool[selected.value])
const slots = ref(2)
const waiting = ref(false)
const accepted = ref(false)
function send() {
  accepted.value = false
  if (slots.value === 4) waiting.value = true
  else slots.value++
}
function drain() {
  if (!slots.value) return
  accepted.value = waiting.value
  if (waiting.value) waiting.value = false
  else slots.value--
}
</script>

<template>
  <figure class="visual">
    <template v-if="figure === 'request'">
      <div class="heading">
        <strong>Two responses, one connection</strong>
        <div class="switch" role="group" aria-label="HTTP protocol">
          <button
            v-for="(p, i) in protocols"
            :key="p.name"
            :aria-pressed="selected === i"
            @click="selected = i"
          >
            {{ p.name }}
          </button>
        </div>
      </div>
      <div class="surface">
        <div class="legend">
          <span>{{ protocol.transport }}</span
          ><span>Delivery order <ArrowRight :size="14" /></span>
        </div>
        <div class="lanes" :class="{ delayed }">
          <span>{{ protocol.a }}</span>
          <div class="long">
            <b v-for="i in 5" :key="i">{{ i - 1 }}</b>
          </div>
          <span>{{ protocol.b }}</span>
          <div class="short" :class="{ multiplex: selected > 0, held: delayed && selected === 1 }">
            <b>Hello!</b>
          </div>
        </div>
        <label class="delay">
          <input type="checkbox" v-model="delayed" /> Delay the packet carrying piece 1
        </label>
      </div>
      <figcaption aria-live="polite">
        {{ delayed ? protocol.delay : protocol.note }}
        <span
          >Illustrated delivery to the client. Each row is one response. Spacing is schematic.</span
        >
      </figcaption>
    </template>
    <template v-else-if="figure === 'layers'">
      <div class="heading">
        <strong>What runs your handler?</strong>
        <div class="switch" role="group" aria-label="Application type">
          <button
            v-for="(l, i) in layers"
            :key="l.name"
            :aria-pressed="selected === i"
            @click="selected = i"
          >
            {{ l.name }}
          </button>
        </div>
      </div>
      <div class="surface stack" :key="layer.name">
        <div v-for="(name, i) in layer.modules" :key="name" :style="{ '--level': i }">
          <component :is="i === 0 ? Layers : name.endsWith('runtime') ? Cpu : Network" :size="15" />
          {{ name }} <small v-if="i === 0">Application</small
          ><small v-if="name.endsWith('runtime')">Worker</small>
        </div>
      </div>
      <figcaption aria-live="polite">
        {{ layer.detail }}
        <span>Selected layers for a TCP connection. HTTP/3 uses QUIC over UDP.</span>
      </figcaption>
    </template>
    <template v-else-if="figure === 'executor'">
      <div class="heading">
        <strong>One worker, two tasks</strong>
        <button class="advance" @click="selected = (selected + 1) % tasks.length">
          {{ task.action }}<RotateCcw v-if="selected === tasks.length - 1" :size="14" /><ArrowRight
            v-else
            :size="15"
          />
        </button>
      </div>
      <div class="surface scheduler">
        <div class="state-labels">
          <span v-for="s in ['Running', 'Ready', 'Waiting', 'Done']" :key="s">{{ s }}</span>
        </div>
        <div class="queues">
          <div v-for="i in 4" :key="i" class="slot" />
          <span
            v-for="(col, i) in task.where"
            :key="i"
            class="job"
            :class="{ finished: col === 3 }"
            :style="{ '--column': col, '--row': i }"
            >{{ i === 0 ? 'A · Read' : 'B · Reply' }}</span
          >
        </div>
      </div>
      <figcaption aria-live="polite">
        <b>{{ selected + 1 }} / {{ tasks.length }}</b> {{ task.text }}
        <span>This example follows a socket read with epoll on Linux.</span>
      </figcaption>
    </template>
    <template v-else-if="figure === 'buffers'">
      <div class="heading">
        <strong>Borrow and return a buffer</strong>
        <button class="advance" @click="selected = (selected + 1) % pool.length">
          {{ buffer.action }}<ArrowRight :size="15" />
        </button>
      </div>
      <div class="surface allocation">
        <div class="bins">
          <div
            v-for="(label, i) in ['Socket A', 'Worker pool', 'Socket B']"
            :key="label"
            :class="{ borrower: buffer.owner === i }"
          >
            <component :is="i === 1 ? Database : Network" :size="18" /><span>{{ label }}</span>
          </div>
          <span class="block" :style="{ '--owner': buffer.owner }">4 KiB</span>
        </div>
      </div>
      <figcaption aria-live="polite">{{ buffer.text }}</figcaption>
    </template>
    <template v-else>
      <div class="heading">
        <strong>Backpressure</strong>
        <div class="commands">
          <button class="advance" :disabled="waiting" @click="send">Send a piece</button>
          <button class="advance" :disabled="!slots" @click="drain">Read a piece</button>
        </div>
      </div>
      <div class="surface pressure">
        <div class="legend">
          <span>Handler · {{ waiting ? 'waiting' : 'ready' }}</span
          ><span>Slow reader</span>
        </div>
        <div class="pieces">
          <div v-for="n in 4" :key="n" :class="{ filled: n <= slots }" />
          <ArrowRight :size="17" />
        </div>
      </div>
      <figcaption aria-live="polite">
        {{
          waiting
            ? 'The buffer is full. The next send is suspended. Read a piece to let it resume.'
            : accepted
              ? 'The reader made space. The pending send resumed and filled the free slot.'
              : slots === 4
                ? 'All slots are full. Try sending another piece.'
                : 'Send faster than the reader drains the buffer to see when the handler waits.'
        }}
        <span>Four slots illustrate the limit. Actual capacity depends on the connection.</span>
      </figcaption>
    </template>
  </figure>
</template>

<style scoped>
.visual {
  container-type: inline-size;
  margin: 26px 0 34px;
  border: 1px solid #353535;
  border-radius: 12px;
  background: #151515;
  overflow: hidden;
}
.heading,
.advance,
.commands,
.legend,
.legend span,
.stack div,
.pieces {
  display: flex;
  align-items: center;
  gap: 9px;
}
.heading,
.legend {
  justify-content: space-between;
  flex-wrap: wrap;
}
.heading {
  padding: 12px 16px;
  border-bottom: 1px solid #333;
}
strong {
  font-weight: 520;
  letter-spacing: -0.02em;
}
.switch {
  padding: 3px;
  border: 1px solid #363636;
}
.switch button,
.advance {
  font-size: 12px;
  padding: 5px 10px;
}
.advance {
  background: #24221d;
  color: var(--gold);
  border-radius: 6px;
  border: 1px solid #51452f;
}
.advance:not(:disabled):hover {
  background: #332e22;
}
.advance:disabled {
  opacity: 0.55;
  cursor: default;
}
.surface {
  padding: 22px 24px;
  background:
    radial-gradient(#ffffff13 0.75px, transparent 1px) center/14px 14px,
    #101010;
  font: 12px/1.45 var(--mono);
}
.legend {
  font-size: 11px;
  color: var(--soft);
  margin-bottom: 16px;
}
.lanes {
  display: grid;
  grid-template-columns: auto 1fr;
  gap: 12px 20px;
  align-items: center;
}
.lanes > span {
  color: #cbcbcb;
}
.lanes > div {
  position: relative;
}
.long {
  display: flex;
  align-items: center;
  gap: 2%;
}
/* Five equal pieces occupy 58% of the lane. A gap before piece 1
   moves everything after it on the same ordered byte stream. */
.delayed {
  --delay: 14%;
}
.long::before,
.short::before {
  content: '';
  position: absolute;
  left: 0;
  right: 0;
  top: 50%;
  border-top: 1px dashed #776344;
}
.short::before {
  border-color: #454545;
}
.lanes b {
  position: relative;
  display: block;
  text-align: center;
  flex: 0 0 10%;
  border: 1px solid #886d3b;
  background: #282216;
  color: var(--gold);
  font-weight: 500;
  border-radius: 4px;
  padding: 5px 0;
}
.short b {
  left: calc(60% + var(--delay, 0%));
  width: 26%;
  color: #e5e5e5;
  border-color: #565656;
  background: #292929;
}
.multiplex b {
  left: 23%;
}
.delay {
  display: flex;
  gap: 7px;
  align-items: center;
  margin-top: 18px;
  color: var(--sub);
  font:
    13px/1.4 Inter,
    sans-serif;
  cursor: pointer;
}
.delay input {
  accent-color: var(--gold);
}
.delayed .long b:nth-child(2) {
  margin-left: var(--delay);
  background: var(--gold);
  color: #20180c;
}
.held b {
  left: calc(23% + var(--delay));
}
.stack {
  display: grid;
  place-items: center;
  gap: 6px;
}
.stack div {
  width: calc(68% + 8% * var(--level));
  max-width: calc(380px + 38px * var(--level));
  padding: 8px 14px;
  border: 1px solid #393939;
  border-radius: 6px;
  background: linear-gradient(115deg, #242424, #171717);
  color: #dedede;
}
.stack div:first-child {
  color: var(--gold);
  border-color: #675739;
}
.stack small {
  margin-left: auto;
  color: var(--soft);
}
.state-labels,
.queues {
  display: grid;
  grid-template-columns: repeat(4, 1fr);
  position: relative;
  gap: 0;
  text-align: center;
}
.state-labels {
  color: var(--sub);
  margin-bottom: 10px;
}
.queues {
  height: 90px;
}
.slot {
  border: 1px dashed #393939;
  margin: 0 3px;
  background: #17171788;
  border-radius: 7px;
}
.job {
  width: calc(25% - 20px);
  position: absolute;
  left: calc(var(--column) * 25% + 10px);
  top: calc(var(--row) * 37px + 10px);
  border-radius: 5px;
  border: 1px solid #836638;
  background: #302717;
  color: var(--gold);
  text-align: center;
  padding: 6px 0;
}
.job:last-child {
  color: #dedede;
  background: #282828;
  border-color: #535353;
}
.job.finished {
  opacity: 0.65;
}
.bins {
  display: grid;
  grid-template-columns: repeat(3, 1fr);
  position: relative;
}
.bins div {
  background: #171717;
  border: 1px solid #363636;
  border-radius: 7px;
  margin: 0 5px;
  padding: 15px 0 56px;
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 7px;
  color: var(--sub);
}
.bins .borrower {
  border-color: #856b3d;
  color: var(--gold);
}
.block {
  position: absolute;
  bottom: 13px;
  left: calc(var(--owner) * 33.3333% + 5%);
  width: 23.3333%;
  text-align: center;
  padding: 6px 0;
  color: #1c170d;
  background: repeating-linear-gradient(-45deg, #eac579 0 4px, #f0d08f 4px 8px);
  border-radius: 4px;
  font-weight: 650;
}
.pieces div {
  flex: 1;
  border-radius: 5px;
  background: #202020;
  border: 1px solid #454545;
  height: 34px;
}
.pieces .filled {
  background: linear-gradient(115deg, #b38a3e, #ebc97e);
  border-color: #eaca87;
}
figcaption {
  font-size: 13px;
  line-height: 1.65;
  color: var(--sub);
  padding: 13px 17px;
  border-top: 1px solid #343434;
}
figcaption b {
  color: var(--gold);
  font: 12px var(--mono);
  margin-right: 10px;
}
figcaption span {
  display: block;
  font-size: 12px;
  color: var(--soft);
  margin-top: 3px;
}
@media (prefers-reduced-motion: no-preference) {
  .long b {
    transition: margin-left 0.48s cubic-bezier(0.2, 0.85, 0.31, 1);
  }
  .short b,
  .job,
  .block {
    transition: left 0.48s cubic-bezier(0.2, 0.85, 0.31, 1);
  }
  .bins div,
  .pieces div {
    transition:
      background 0.2s,
      border-color 0.2s;
  }
  .stack div {
    animation: stack-in 0.3s backwards;
    animation-delay: calc(var(--level) * 70ms);
  }
  @keyframes stack-in {
    from {
      opacity: 0;
      transform: translateY(-9px);
    }
  }
}
@container (max-width:480px) {
  .surface {
    padding: 20px 10px;
    font-size: 10px;
  }
  .heading,
  figcaption {
    padding: 12px;
  }
  .lanes {
    gap: 12px;
  }
  .state-labels {
    font-size: 10px;
  }
  .job {
    width: calc(25% - 8px);
    left: calc(var(--column) * 25% + 4px);
    font-size: 9px;
  }
  .slot {
    margin: 0 1px;
  }
  .bins div {
    margin: 0 2px;
  }
  .stack div {
    padding: 8px;
  }
  .stack small {
    display: none;
  }
  .switch button,
  .advance {
    font-size: 11px;
    padding: 5px 8px;
  }
}
</style>
