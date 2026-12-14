<script setup>
// Deterministic positions keep the server and the hydrated sky identical.
const stars = Array.from({ length: 256 }, (_, i) => ({
  x: ((((i + 1) * 1499) % 997) / 997) * 1120,
  y: ((((i + 7) * (i + 17) * 517) % 761) / 761) * 342,
  r: [0.63, 0.9, 1.15, 0.8, 0.65][i % 5],
  opacity: 0.22 + ((i * 77) % 57) / 100,
}))
const lights = [
  [642, 86, 5],
  [760, 58, 4],
  [819, 193, 5],
  [910, 57, 6],
  [704, 244, 3.5],
  [1011, 154, 4],
  [379, 90, 3],
  [576, 192, 3.5],
]
</script>
<template>
  <div class="sky" aria-hidden="true">
    <svg viewBox="0 0 1120 342" fill="none">
      <defs>
        <radialGradient id="haze">
          <stop stop-color="#ecc879" stop-opacity=".08" />
          <stop offset="1" stop-color="#edc677" stop-opacity="0" />
        </radialGradient>
        <linearGradient id="arc">
          <stop stop-color="#afafaf" stop-opacity="0" />
          <stop offset=".56" stop-color="#e9c47b" stop-opacity=".44" />
          <stop offset="1" stop-color="#b4b4b4" stop-opacity="0" />
        </linearGradient>
        <path
          id="glint"
          d="M0-1 C.08-.18 .16-.08 1 0 .16.08 .08.18 0 1 -.08.18 -.16.08 -1 0 -.16-.08 -.08-.18 0-1Z"
        />
      </defs>
      <ellipse cx="800" cy="135" rx="300" ry="182" fill="url(#haze)" />
      <g fill="#f2f2f2">
        <circle
          v-for="(s, i) in stars"
          :key="i"
          :cx="s.x"
          :cy="s.y"
          :r="s.r"
          :opacity="s.opacity"
        />
      </g>
      <g stroke="url(#arc)" stroke-width=".9">
        <ellipse cx="805" cy="137" rx="359" ry="91" transform="rotate(-16 805 137)" opacity=".5" />
        <ellipse cx="803" cy="136" rx="286" ry="67" transform="rotate(-22 803 136)" />
        <path d="M491 95Q782 191 1118 62" opacity=".6" stroke-dasharray="2 6" />
        <path
          d="M694 245L694 88L787 178L880 88V245"
          stroke="#eac579"
          opacity=".72"
          stroke-dasharray="2 5"
          stroke-linecap="round"
          stroke-width="1.3"
        />
      </g>
      <g v-for="[x, y, r] in lights" :key="x" :transform="'translate(' + x + ' ' + y + ')'">
        <use href="#glint" :transform="'scale(' + r + ')'" fill="#fff7df" />
      </g>
      <g
        v-for="[x, y, r] in [
          [694, 245, 3],
          [694, 88, 8],
          [787, 178, 6],
          [880, 88, 8],
          [880, 245, 3],
        ]"
        :key="x + '-' + y"
        :transform="'translate(' + x + ' ' + y + ')'"
      >
        <circle :r="r * 7" fill="url(#haze)" />
        <circle :r="r + 6" stroke="#eac579" opacity=".2" />
        <use v-if="r > 3" href="#glint" :transform="'scale(' + r * 1.5 + ')'" fill="#ffe09d" />
        <circle :r="2.5" fill="#ffedbd" />
      </g>
    </svg>
  </div>
</template>
<style scoped>
.sky {
  position: absolute;
  pointer-events: none;
  z-index: -1;
  left: 50%;
  transform: translateX(-50%);
  width: 100vw;
  max-width: 1520px;
  top: 0;
  height: 335px;
  overflow: hidden;
  mask-image: linear-gradient(black 72%, transparent);
}
svg {
  position: absolute;
  left: 50%;
  width: 1190px;
  transform: translateX(-47%);
  mask-image: linear-gradient(to right, transparent, #0003 31%, black 55%, black 87%, transparent);
}
@media (max-width: 980px) {
  svg {
    width: 1030px;
    transform: translateX(-49%);
  }
}
@media (max-width: 750px) {
  svg {
    width: 780px;
    transform: translateX(-52%);
  }
}
@media (max-width: 580px) {
  svg {
    width: 540px;
    transform: translateX(-49%);
    top: 11px;
    opacity: 0.9;
  }
}
@media (max-width: 430px) {
  svg {
    width: 430px;
    transform: translateX(-47%);
    top: 12px;
    mask-image: linear-gradient(90deg, transparent 37%, black 59%);
  }
}
</style>
