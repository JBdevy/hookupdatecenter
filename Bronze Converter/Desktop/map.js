'use strict';

const byId = id => document.getElementById(id);
const piano = byId('piano');
const ctx = piano.getContext('2d');
const api = window.bronze;
const clamp = (n, lo, hi) => Math.max(lo, Math.min(hi, n));
const black = note => [1, 3, 6, 8, 10].includes((note + 12) % 12);
const name = note => ['C','C♯','D','D♯','E','F','F♯','G','G♯','A','A♯','B'][note % 12] + (Math.floor(note / 12) - 2);
const pianoLow = 21, pianoHigh = 108;

let map;
let gesture;
let hover;
let selectedZones = new Set();
let sounding = -1;
let soundingVelocity = 0;
let polling = false;
let statusBase = byId('status').textContent;
let errorTimeout;

function showMapError(message) {
  const output = byId('mapError');
  output.textContent = message.replace(/^Error invoking remote method '[^']+': (?:Error: )?/, '');
  output.hidden = false;
  clearTimeout(errorTimeout);
  errorTimeout = setTimeout(() => { output.hidden = true; }, 5000);
}

if (api.version) byId('appVersion').textContent = 'v' + api.version;

const cleanupDialog = byId('cleanupDialog');
cleanupDialog.addEventListener('cancel', event => event.preventDefault());
api.onCleanup(({ progress, message }) => {
  if (!cleanupDialog.open) cleanupDialog.showModal();
  byId('cleanupStatus').textContent = message;
  byId('cleanupProgress').value = progress;
});

function coordinates() {
  const bounds = piano.getBoundingClientRect();
  const keyHeight = clamp(bounds.height * 0.18, 50, 91);
  return { width: bounds.width, height: bounds.height, lo: pianoLow, hi: pianoHigh, keyHeight,
    left: 29, right: bounds.width, top: 17, bottom: bounds.height - keyHeight - 16 };
}

// Cada nota é uma coluna do grid com a mesma largura, e a parte de cima de toda
// tecla (branca ou preta) é exatamente essa coluna. As bases das brancas seguem
// o piano de verdade: as divisões E/F e B/C descem retas na linha do grid, e as
// outras ficam escondidas sob as pretas (C-D-E dividem 5 colunas, F-G-A-B 7).
const whiteBase = { 0: [0, 5 / 3], 2: [5 / 3, 10 / 3], 4: [10 / 3, 5], 5: [5, 6.75],
  7: [6.75, 8.5], 9: [8.5, 10.25], 11: [10.25, 12] };
const baseColumn = (note, side) => {
  const pc = (note + 12) % 12;
  return note - pc + whiteBase[pc][side];
};
const columnWidth = g => (g.right - g.left) / (baseColumn(g.hi, 1) - baseColumn(g.lo, 0));
const xForColumn = (g, column) => g.left + (column - baseColumn(g.lo, 0)) * columnWidth(g);
// Sem sobras nas laterais: a coluna do A-1 começa na borda esquerda e a do C7
// termina na direita, como no piano (as duas não têm preta ao lado).
const xFor = (g, note) => note <= g.lo ? g.left : note > g.hi ? g.right : xForColumn(g, note);
const yFor = (g, edge) => g.bottom - (edge - 1) * (g.bottom - g.top) / 127;
const noteAt = (g, x) => clamp(g.lo + Math.floor((x - xForColumn(g, g.lo)) / columnWidth(g)), g.lo, g.hi);
const valueAt = (g, y) => clamp(Math.round(1 + (g.bottom - y) * 127 / (g.bottom - g.top)), 1, 127);

function inGrid(g, x, y) {
  return y >= g.top && y < g.bottom && x >= g.left && x <= g.right;
}

function selectionBox(g, start, end) {
  const left = clamp(Math.min(start.x, end.x), 0, g.width - 1);
  const top = clamp(Math.min(start.y, end.y), g.top, g.bottom - 1);
  return { left, top,
    right: clamp(Math.max(start.x, end.x), left + 1, g.width),
    bottom: clamp(Math.max(start.y, end.y), top + 1, g.bottom) };
}

const selectionKey = (zone, layer) => zone.note + ':' + layer.low;

function cellsInBox(g, box) {
  return (map?.zones ?? []).flatMap(zone => {
    if (zone.high < g.lo || zone.low > g.hi
        || Math.min(xFor(g, zone.high + 1), g.right) <= box.left
        || Math.max(xFor(g, zone.low), g.left) >= box.right) return [];
    return zone.layers
      .filter(layer => yFor(g, layer.low) > box.top && yFor(g, layer.high + 1) < box.bottom)
      .map(layer => ({ zone, layer }));
  });
}

const blackKeyHeight = g => g.keyHeight * 0.66;

function keyGeometry(g, note) {
  const upperLeft = xFor(g, note), upperRight = xFor(g, note + 1);
  if (black(note)) return { left: upperLeft, right: upperRight, upperLeft, upperRight,
    top: g.bottom, height: blackKeyHeight(g), upperHeight: blackKeyHeight(g) };
  return { left: xForColumn(g, baseColumn(note, 0)), right: xForColumn(g, baseColumn(note, 1)),
    upperLeft, upperRight,
    top: g.bottom, height: g.keyHeight, upperHeight: blackKeyHeight(g) };
}

function keyHit(g, x, y) {
  for (const shade of [true, false]) {
    for (let n = g.lo; n <= g.hi; n++) {
      if (black(n) !== shade) continue;
      const k = keyGeometry(g, n);
      if (y < k.top || y > k.top + k.height) continue;
      const upper = y < k.top + k.upperHeight;
      const left = upper ? k.upperLeft : k.left, right = upper ? k.upperRight : k.right;
      if (x >= left && x < right) return { note: n, key: k };
    }
  }
  return null;
}

// Contorno da branca: coluna em cima, base larga embaixo, cantos de baixo arredondados.
function whiteKeyPath(k, gap) {
  const ul = k.upperLeft + gap, ur = k.upperRight - gap;
  const bl = k.left + gap, br = k.right - gap;
  const mid = k.top + k.upperHeight, bottom = k.top + k.height, r = 3;
  ctx.moveTo(ul, k.top);
  ctx.lineTo(ur, k.top);
  ctx.lineTo(ur, mid);
  ctx.lineTo(br, mid);
  ctx.arcTo(br, bottom, br - r, bottom, r);
  ctx.arcTo(bl, bottom, bl, bottom - r, r);
  ctx.lineTo(bl, mid);
  ctx.lineTo(ul, mid);
  ctx.closePath();
}

function keyFinish(y, height, top, face, edge) {
  const finish = ctx.createLinearGradient(0, y, 0, y + height);
  finish.addColorStop(0, top);
  finish.addColorStop(0.20, face);
  finish.addColorStop(0.91, face);
  finish.addColorStop(0.93, edge);
  finish.addColorStop(1, edge);
  return finish;
}

function draw() {
  const g = coordinates();
  if (!g.width || !g.height) return;
  const dpr = window.devicePixelRatio;
  if (piano.width !== Math.round(g.width * dpr) || piano.height !== Math.round(g.height * dpr)) {
    piano.width = Math.round(g.width * dpr);
    piano.height = Math.round(g.height * dpr);
  }
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, g.width, g.height);
  ctx.fillStyle = '#272727';
  ctx.fillRect(g.left, g.top, g.right - g.left, g.bottom - g.top);
  for (let n = g.lo; n <= g.hi; n++) {
    const x = xFor(g, n);
    ctx.fillStyle = n % 12 === 0 ? '#515151' : '#373737';
    ctx.fillRect(x, g.top, n % 12 === 0 ? 1.2 : 0.6, g.bottom - g.top);
  }
  ctx.font = '500 10px Inter';
  ctx.textAlign = 'right';
  for (const edge of [1, 17, 33, 49, 65, 81, 97, 113, 128]) {
    const y = yFor(g, edge);
    ctx.fillStyle = '#474747';
    ctx.fillRect(g.left, y, g.right - g.left, 1);
    ctx.fillStyle = '#d5d5d5';
    ctx.fillText(Math.min(127, edge), g.left - 5, y + 3);
  }

  const box = gesture?.action === 'selectZones' && gesture.moved ? selectionBox(g, gesture, gesture.end) : null;
  const highlighted = box ? new Set(cellsInBox(g, box).map(({ zone, layer }) => selectionKey(zone, layer))) : selectedZones;
  const outlines = [];
  if (map) {
    const layers = document.body.dataset.samples;
    const suffix = highlighted.size ? ' · ' + highlighted.size + ' selecionadas' : '';
    const summary = (g.hi - g.lo + 1) + ' teclas · ' + map.zones.length + ' zonas · ' + layers + ' camadas' + suffix;
    if (byId('zoneCount').textContent !== summary) byId('zoneCount').textContent = summary;
  }
  for (const zone of map?.zones ?? []) {
    if (zone.high < g.lo || zone.low > g.hi) continue;
    const xx = xFor(g, Math.max(g.lo, zone.low));
    const width = Math.max(1, xFor(g, Math.min(g.hi, zone.high) + 1) - xx);
    const active = zone.note === map.root;
    const tint = '#ac73ff';
    let hasSelection = false;
    for (const layer of zone.layers) {
      const top = yFor(g, layer.high + 1);
      const height = yFor(g, layer.low) - top;
      const chosen = active && map.selectedVelocity >= layer.low && map.selectedVelocity <= layer.high;
      ctx.fillStyle = tint + (chosen ? '59' : active ? '42' : '2e');
      ctx.fillRect(xx + 0.5, top + 0.5, width - 1, height - 1);
      if (highlighted.has(selectionKey(zone, layer)) || (!box && !highlighted.size && chosen)) {
        hasSelection = true;
        outlines.push({ left: xx, top, width, height });
      } else {
        ctx.strokeStyle = '#7649b3';
        ctx.lineWidth = 0.8;
        ctx.strokeRect(xx + 0.5, top + 0.5, width - 1, height - 1);
      }
    }
    if (active && !hasSelection && width >= 16) {
      ctx.fillStyle = tint;
      ctx.fillRect(xx, g.top, width, 2);
      ctx.fillRect(xx, g.bottom - 12, 3, 12);
      ctx.fillRect(xx + width - 3, g.bottom - 12, 3, 12);
    }
    const horizontal = hover?.zone.note === zone.note && ['split', 'boundary'].includes(hover.action);
    if (!gesture && horizontal) {
      const edge = hover.action === 'split' ? 128 : hover.previous;
      ctx.fillStyle = '#f2c9a5';
      ctx.fillRect(xx, yFor(g, edge) - 1.5, width, 3);
    }
  }

  ctx.save();
  ctx.beginPath();
  ctx.rect(g.left, g.bottom, g.right - g.left, g.keyHeight + 1);
  ctx.clip();
  const marked = new Set(map?.zones.map(zone => zone.note) ?? []);
  if (gesture?.action === 'keyboardRange' && gesture.moved) {
    const low = Math.min(gesture.note, gesture.end);
    const high = Math.max(gesture.note, gesture.end);
    for (let note = low; note <= high; ++note) {
      if (gesture.marked) marked.add(note);
      else marked.delete(note);
    }
  }
  for (const blackKey of [false, true]) {
    const height = g.keyHeight * (blackKey ? 0.66 : 1);
    const finishes = blackKey
      ? { normal: keyFinish(g.bottom, height, '#16161b', '#34343d', '#18181e'),
          marked: keyFinish(g.bottom, height, '#4f2a7f', '#8752c5', '#482869'),
          sounding: keyFinish(g.bottom, height, '#245c48', '#71ba9a', '#2c7056') }
      : { normal: keyFinish(g.bottom, height, '#a7a6ae', '#efedf2', '#b8b5c0'),
          muted: keyFinish(g.bottom, height, '#82818b', '#adabb6', '#82808d'),
          marked: keyFinish(g.bottom, height, '#8965b9', '#c8a8fa', '#9169c8'),
          sounding: keyFinish(g.bottom, height, '#63a98d', '#afe5cd', '#6db79a') };
    for (let n = g.lo; n <= g.hi; n++) {
      if (black(n) !== blackKey) continue;
      const key = keyGeometry(g, n);
      const width = Math.max(2, key.right - key.left - (blackKey ? 0.6 : 0.8));
      const active = n >= (map?.low ?? 21) && n <= (map?.high ?? 108);
      ctx.fillStyle = n === sounding ? finishes.sounding : marked.has(n) ? finishes.marked
        : blackKey || active ? finishes.normal : finishes.muted;
      ctx.beginPath();
      if (blackKey) {
        ctx.save();
        ctx.shadowColor = '#000a';
        ctx.shadowBlur = 3;
        ctx.shadowOffsetY = 2;
      }
      if (blackKey) ctx.roundRect(key.left + 0.3, key.top, width, key.height, [0, 0, 2, 2]);
      else whiteKeyPath(key, 0.4);
      ctx.fill();
      if (blackKey) ctx.restore();
      ctx.fillStyle = blackKey ? '#fff3' : '#fff6';
      ctx.fillRect(key.left + 1, key.top + 3, 0.65, key.height * 0.84);
      if (n === g.lo || n % 12 === 0) {
        ctx.fillStyle = '#38323e';
        ctx.font = '650 ' + (width >= 13 ? 10 : 8) + 'px Inter';
        ctx.textAlign = 'center';
        ctx.fillText(name(n), key.left + width / 2, key.top + key.height - 10, width - 2);
      }
    }
  }
  ctx.restore();
  ctx.fillStyle = '#c7becf';
  ctx.font = '600 10px Inter';
  ctx.textAlign = 'left';
  ctx.fillText(name(g.lo), g.left + 1, g.height - 4);
  ctx.textAlign = 'right';
  ctx.fillText(name(g.hi), g.right - 2, g.height - 4);

  // Clique direito numa tecla: linha no grid na altura da velocity tocada.
  if (sounding >= 0 && soundingVelocity > 0) {
    const row = (yFor(g, soundingVelocity) + yFor(g, soundingVelocity + 1)) / 2;
    const columnLeft = xFor(g, sounding), columnRight = xFor(g, sounding + 1);
    ctx.save();
    ctx.fillStyle = '#71ba9a1f';
    ctx.fillRect(columnLeft, g.top, columnRight - columnLeft, g.bottom - g.top);
    ctx.strokeStyle = '#71ba9a';
    ctx.lineWidth = 1.5;
    ctx.setLineDash([6, 4]);
    ctx.beginPath();
    ctx.moveTo(g.left, row);
    ctx.lineTo(g.right, row);
    ctx.stroke();
    ctx.setLineDash([]);
    ctx.fillStyle = '#afe5cd';
    ctx.beginPath();
    ctx.arc((columnLeft + columnRight) / 2, row, 3.5, 0, Math.PI * 2);
    ctx.fill();
    const label = 'Vel ' + soundingVelocity;
    ctx.font = '650 10px Inter';
    const width = ctx.measureText(label).width + 12;
    const center = (columnLeft + columnRight) / 2;
    const labelLeft = clamp(center - width / 2, g.left + 2, g.right - width - 2);
    const labelTop = row - 22 < g.top ? row + 6 : row - 22;
    ctx.fillStyle = '#1d3a2f';
    ctx.beginPath();
    ctx.roundRect(labelLeft, labelTop, width, 16, 4);
    ctx.fill();
    ctx.fillStyle = '#d7f5e7';
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.fillText(label, labelLeft + width / 2, labelTop + 8.5);
    ctx.restore();
  }

  if (box) {
    ctx.fillStyle = '#accfff23';
    ctx.fillRect(box.left, box.top, box.right - box.left, box.bottom - box.top);
    ctx.strokeStyle = '#b9d7ff';
    ctx.lineWidth = 1;
    ctx.setLineDash([4, 3]);
    ctx.strokeRect(box.left, box.top, box.right - box.left, box.bottom - box.top);
    ctx.setLineDash([]);
  } else if (gesture?.moved && gesture.action !== 'keyboardRange') {
    ctx.strokeStyle = gesture.merge || gesture.join ? '#ef9e8c' : '#f4c396';
    if (gesture.action === 'edge' || gesture.merge || gesture.join) ctx.setLineDash([4, 3]);
    ctx.lineWidth = 2;
    ctx.beginPath();
    if (gesture.action === 'edge') {
      const x = xFor(g, gesture.edge + (gesture.side === 'right' ? 1 : 0));
      ctx.moveTo(x, g.top);
      ctx.lineTo(x, g.bottom);
    } else {
      const y = gesture.merge ? g.top : yFor(g, gesture.velocity);
      const left = xFor(g, gesture.zone.low);
      const right = xFor(g, gesture.zone.high + 1);
      if (gesture.group) {
        for (const target of gesture.group.targets) {
          const row = yFor(g, groupVelocity(gesture.group, target, gesture.velocity, gesture.delta));
          ctx.moveTo(xFor(g, target.zone.low), row);
          ctx.lineTo(xFor(g, target.zone.high + 1), row);
        }
      } else {
        ctx.moveTo(left, y);
        ctx.lineTo(right, y);
      }
      if (!gesture.merge) {
        ctx.fillStyle = '#31251b';
        ctx.fillRect(2, y - 8, g.left - 5, 16);
        ctx.fillStyle = '#f4c396';
        ctx.font = '650 11px Inter';
        ctx.textAlign = 'right';
        ctx.fillText(gesture.velocity, g.left - 5, y + 4);
      }
    }
    ctx.stroke();
    ctx.setLineDash([]);
  }

  ctx.fillStyle = '#ff4d4d';
  for (const { left, top, width, height } of outlines) {
    const edge = Math.min(1, width / 2, height / 2);
    ctx.fillRect(left, top, width, edge);
    ctx.fillRect(left, top + height - edge, width, edge);
    ctx.fillRect(left, top, edge, height);
    ctx.fillRect(left + width - edge, top, edge, height);
  }
}

function update(next) {
  if (!next || !Array.isArray(next.zones)) return;
  map = next;
  const cells = new Set(map.zones.flatMap(zone => zone.layers.map(layer => selectionKey(zone, layer))));
  selectedZones = new Set([...selectedZones].filter(key => cells.has(key)));
  byId('mapEmpty').hidden = Boolean(map.zones.length);
  const layers = map.zones.reduce((total, zone) => total + zone.layers.length, 0);
  document.body.dataset.samples = layers;
  if (map.status) statusBase = map.status;
  if (!gesture && sounding < 0) byId('status').textContent = statusBase;
  draw();
}

async function act(action, args = {}, selectionAfter) {
  try {
    const response = await api.request('map', { action, ...args });
    if (typeof response === 'string' && response) showMapError(response);
    else {
      if (selectionAfter && response?.zones) selectedZones = selectionAfter(response.zones);
      update(response);
    }
  } catch (error) {
    showMapError(error.message);
  }
}

function intent(g, x, y) {
  if (y < g.top - 8 || y > g.bottom || x < g.left - 4 || x > g.right + 4) return null;
  const note = noteAt(g, x);
  const inside = map.zones.find(z => z.low <= note && z.high >= note);
  const active = map.zones.find(z => z.note === map.root);
  const topDistance = Math.abs(y - g.top);
  const boundary = inside?.layers.slice(1)
    .map(layer => ({ velocity: layer.low, distance: Math.abs(yFor(g, layer.low) - y) }))
    .sort((a, b) => a.distance - b.distance)[0];
  if (inside && topDistance <= 10) {
    if (boundary && boundary.distance < topDistance && boundary.distance <= 7)
      return { action: 'boundary', zone: inside, previous: boundary.velocity };
    return { action: 'split', zone: inside };
  }
  for (const zone of [active, inside, ...map.zones].filter(Boolean)) {
    const left = xFor(g, zone.low), right = xFor(g, zone.high + 1);
    const tolerance = Math.min(5, (right - left) * 0.24);
    for (const [edge, side] of [[left, 'left'], [right, 'right']])
      if (Math.abs(edge - x) <= tolerance) return { action: 'edge', zone, side };
  }
  if (!inside) return null;
  if (boundary && boundary.distance <= 7)
    return { action: 'boundary', zone: inside, previous: boundary.velocity };
  return { action: 'select', zone: inside };
}

function position(event) {
  const rect = piano.getBoundingClientRect();
  return { x: event.clientX - rect.left, y: event.clientY - rect.top };
}

function limitKeyEdge({ zone, side }, note) {
  const index = map.zones.findIndex(entry => entry.note === zone.note);
  if (side === 'left') {
    const previous = map.zones[index - 1];
    return clamp(note, previous ? previous.high + 1 : map.low, zone.note);
  }
  const next = map.zones[index + 1];
  return clamp(note, zone.note, next ? next.low - 1 : map.high);
}

function planVelocityGroup(target, y, g) {
  if (!['split', 'boundary'].includes(target.action) || selectedZones.size < 2) return null;
  const absolute = target.action === 'split';
  const upper = target.zone.layers.find(layer => layer.low === target.previous);
  const lower = target.zone.layers.find(layer => layer.high + 1 === target.previous);
  const upperSelected = upper && selectedZones.has(selectionKey(target.zone, upper));
  const lowerSelected = lower && selectedZones.has(selectionKey(target.zone, lower));
  const ownsTarget = absolute
    ? target.zone.layers.some(layer => selectedZones.has(selectionKey(target.zone, layer)))
    : upperSelected || lowerSelected;
  if (!ownsTarget) return null;
  const moveUpperEdge = lowerSelected && (!upperSelected || y >= yFor(g, target.previous));
  const targets = [];
  const selected = [];
  const byRoot = new Map();
  let min = -126, max = 126;
  for (const zone of map.zones) {
    const layers = zone.layers.filter(layer => selectedZones.has(selectionKey(zone, layer)));
    if (!layers.length) continue;
    for (const layer of layers) selected.push({ zone, layer });
    const edges = absolute ? new Set([layers.at(-1).high + 1])
      : new Set(layers.map(layer => moveUpperEdge ? layer.high + 1 : layer.low)
        .filter(edge => edge > 1 && edge < 128));
    if (!edges.size && zone.layers.length === 1) edges.add(128);
    byRoot.set(zone.note, edges);
    for (const previous of edges) targets.push({ zone, previous });
    if (absolute) continue;
    for (const layer of zone.layers) {
      const lowMoves = edges.has(layer.low);
      const highMoves = layer.high < 127 && edges.has(layer.high + 1);
      const width = layer.high + 1 - layer.low;
      if (lowMoves && !highMoves) max = Math.min(max, width);
      if (!lowMoves && highMoves) min = Math.max(min, -width);
    }
  }
  return targets.length > 1 ? { targets, selected, byRoot, min, max, absolute } : null;
}

function groupVelocity(group, { zone, previous }, velocity, delta) {
  if (previous === 128) return velocity;
  if (!group.absolute) return previous + delta;
  const upper = zone.layers.findIndex(layer => layer.low === previous);
  const low = zone.layers[upper - 1].low;
  const high = zone.layers[upper].high + 1;
  return clamp(velocity, low === 1 ? 2 : low, high === 128 ? 127 : high);
}

function selectedAfterShift(group, velocity, delta, zones) {
  const keys = new Set();
  const byRoot = new Map(zones.map(zone => [zone.note, zone]));
  for (const { zone, layer } of group.selected) {
    const edges = group.byRoot.get(zone.note);
    const next = byRoot.get(zone.note);
    if (!next) continue;
    const moved = edge => edges?.has(edge) ? groupVelocity(group, { zone, previous: edge }, velocity, delta) : edge;
    const low = moved(layer.low);
    const high = moved(layer.high + 1) - 1;
    const point = clamp(low <= high || low > layer.low ? low : high, 1, 127);
    const match = next.layers.find(entry => point >= entry.low && point <= entry.high);
    if (match) keys.add(selectionKey(next, match));
  }
  return keys;
}

piano.addEventListener('contextmenu', event => event.preventDefault());
piano.addEventListener('pointerdown', event => {
  if (!map) return;
  const g = coordinates();
  const { x, y } = position(event);
  if (y >= g.bottom && x >= g.left && x <= g.right) {
    const hit = keyHit(g, x, y);
    if (!hit) return;
    if (event.button === 0) {
      gesture = { action: 'keyboardRange', note: hit.note, end: hit.note, x, moved: false,
        marked: !map.zones.some(zone => zone.note === hit.note) };
      piano.setPointerCapture(event.pointerId);
    } else if (event.button === 2) {
      sounding = hit.note;
      const velocity = clamp(Math.round(1 + (y - hit.key.top) / hit.key.height * 126), 1, 127);
      soundingVelocity = velocity;
      statusBase = name(hit.note) + ' · Velocity ' + velocity;
      byId('status').textContent = statusBase;
      piano.setPointerCapture(event.pointerId);
      act('audition', { note: hit.note, velocity });
      draw();
    }
    return;
  }
  if (event.button !== 0) return;
  const target = intent(g, x, y);
  if (target?.action === 'select' || (!target && inGrid(g, x, y))) {
    gesture = { action: 'selectZones', x, y, end: { x, y }, moved: false,
      click: target ? { note: target.zone.note, velocity: valueAt(g, y) } : null };
    hover = null;
    piano.setPointerCapture(event.pointerId);
    return;
  }
  if (!target) return;
  gesture = { ...target, x, y, edge: noteAt(g, x), velocity: valueAt(g, y), moved: false,
    group: planVelocityGroup(target, y, g), delta: 0 };
  piano.setPointerCapture(event.pointerId);
});
piano.addEventListener('pointermove', event => {
  if (!map) return;
  const g = coordinates();
  const { x, y } = position(event);
  if (!gesture) {
    hover = intent(g, x, y);
    piano.style.cursor = hover?.action === 'edge' ? 'ew-resize'
      : ['split', 'boundary'].includes(hover?.action) ? 'ns-resize'
      : inGrid(g, x, y) ? 'crosshair'
      : y >= g.bottom && x >= g.left && x <= g.right ? 'pointer' : 'default';
    draw();
    return;
  }
  if (gesture.action === 'keyboardRange') {
    const keyX = clamp(x, g.left, g.right - 0.1);
    const keyY = clamp(y, g.bottom, g.bottom + g.keyHeight - 1);
    const note = keyHit(g, keyX, keyY)?.note ?? noteAt(g, keyX);
    if (!gesture.moved && Math.abs(gesture.x - x) >= 4 && note !== gesture.note) {
      gesture.moved = true;
    }
    if (gesture.moved) {
      gesture.end = note;
      draw();
    }
    return;
  }
  if (gesture.action === 'selectZones') {
    gesture.end = { x, y };
    gesture.moved ||= Math.abs(gesture.x - x) >= 4 || Math.abs(gesture.y - y) >= 4;
    draw();
    return;
  }
  gesture.moved ||= gesture.action === 'edge'
    ? Math.abs(gesture.x - x) >= 4 : Math.abs(gesture.y - y) >= 4;
  if (gesture.action === 'edge') gesture.edge = limitKeyEdge(gesture, noteAt(g, x));
  gesture.velocity = valueAt(g, y);
  gesture.merge = gesture.action === 'boundary' && y <= g.top + 2;
  gesture.join = false;
  if (gesture.group?.absolute) {
    gesture.velocity = Math.max(2, gesture.velocity);
  } else if (gesture.group) {
    const { min, max } = gesture.group;
    let delta = clamp(gesture.velocity - gesture.previous, min, max);
    if (y <= yFor(g, gesture.previous + max) + 4) delta = max;
    else if (y >= yFor(g, gesture.previous + min) - 4) delta = min;
    gesture.delta = delta;
    gesture.velocity = gesture.previous + delta;
    gesture.merge = false;
    gesture.join = delta === min || delta === max;
  } else if (gesture.action === 'boundary' && !gesture.merge) {
    const layers = gesture.zone.layers;
    const upper = layers.findIndex(layer => layer.low === gesture.previous);
    if (upper > 0) {
      const low = layers[upper - 1].low;
      const high = layers[upper].high + 1;
      if (high < 128 && y <= yFor(g, high) + 4) {
        gesture.velocity = high;
        gesture.join = true;
      } else if (low > 1 && y >= yFor(g, low) - 4) {
        gesture.velocity = low;
        gesture.join = true;
      } else {
        gesture.velocity = clamp(gesture.velocity, low + 1, high - 1);
      }
    }
  } else if (gesture.action === 'split') {
    const existing = gesture.zone.layers.slice(1).find(layer => Math.abs(yFor(g, layer.low) - y) <= 4);
    if (existing) {
      gesture.velocity = existing.low;
      gesture.join = true;
    }
  }
  draw();
});

function release() {
  if (sounding >= 0) {
    act('audition', { note: sounding, velocity: 0 });
    sounding = -1;
    soundingVelocity = 0;
  }
  draw();
}
piano.addEventListener('pointerup', event => {
  if (gesture?.action === 'keyboardRange') {
    const { note, end, marked, moved } = gesture;
    gesture = null;
    if (moved) act('markRange', { note, end, marked });
    else act('mark', { note });
    release();
    return;
  }
  if (gesture?.action === 'selectZones') {
    const g = coordinates();
    const end = position(event);
    const selection = gesture.moved ? cellsInBox(g, selectionBox(g, gesture, end)) : [];
    const hit = end.x >= gesture.x ? selection[0] : selection.at(-1);
    const focus = hit ? { note: hit.zone.note, velocity: hit.layer.trigger } : gesture.click;
    selectedZones = new Set(selection.map(({ zone, layer }) => selectionKey(zone, layer)));
    gesture = null;
    if (focus) act('select', focus);
    release();
    return;
  }
  if (gesture) {
    const { action, zone, side, edge, velocity, previous, moved, merge, group, delta } = gesture;
    gesture = null;
    if (moved && group) {
      act('velocityGroup', { note: zone.note, velocity, delta, absolute: group.absolute,
        targets: group.targets.map(target => ({ note: target.zone.note, previous: target.previous })) },
      zones => selectedAfterShift(group, velocity, delta, zones));
    } else if (moved) act(merge ? 'merge' : action, { note: zone.note, side, edge, velocity, previous });
    else act('select', { note: zone.note, velocity });
  }
  release();
});
piano.addEventListener('pointerleave', () => { hover = null; if (!gesture) draw(); });
piano.addEventListener('pointercancel', () => { gesture = null; hover = null; release(); });
window.addEventListener('blur', () => { gesture = null; release(); });

piano.addEventListener('keydown', event => {
  if (event.key === 'Escape') {
    selectedZones.clear();
    draw();
  }
});
for (const [button, action] of [['importBz', 'open'], ['saveBz', 'save']]) {
  byId(button).addEventListener('click', async () => {
    try {
      const result = await api.project(action);
      if (!result) return;
      if (action === 'open') {
        selectedZones.clear();
        update(result);
      }
      statusBase = action === 'open' ? 'Mapa .Bz importado.' : 'Mapa salvo em ' + result.saved;
      byId('status').textContent = statusBase;
    } catch (error) {
      showMapError(error.message);
    }
  });
}

const pluginButton = byId('openPlugin');
const pluginDialog = byId('pluginDialog');
const editPlugin = byId('editPlugin');
const recentPlugins = byId('recentPlugins');
pluginButton.addEventListener('click', () => pluginDialog.showModal());
byId('closePlugin').addEventListener('click', () => pluginDialog.close());

async function refreshRecentPlugins() {
  const entries = await api.recentPlugins();
  const labels = new Map();
  for (const { name } of entries) labels.set(name, (labels.get(name) ?? 0) + 1);
  recentPlugins.replaceChildren(new Option('Recentes', ''), ...entries.map(entry => {
    const label = labels.get(entry.name) > 1 ? entry.name + ' · ' + entry.path : entry.name;
    return new Option(label, entry.path);
  }));
  if (!entries.length) {
    const message = new Option('Nenhum plugin recente', '');
    message.disabled = true;
    recentPlugins.append(message);
  }
}

// Janela "Abrindo o plugin": alguns instrumentos levam dezenas de segundos
// para abrir, e o motor fica ocupado até terminar.
const pluginLoading = byId('pluginLoading');
pluginLoading.addEventListener('cancel', event => event.preventDefault());
let pluginLoadingTimer;

function showPluginLoading(path) {
  const name = path ? String(path).split(/[\\/]/).pop().replace(/\.(vst3|component|dll)$/i, '').replace(/^AudioUnit:.*\//, '') : '';
  byId('pluginLoadingName').textContent = name || pluginButton.title || '';
  const started = Date.now();
  const time = byId('pluginLoadingTime');
  time.textContent = '';
  clearInterval(pluginLoadingTimer);
  pluginLoadingTimer = setInterval(() => {
    const seconds = Math.floor((Date.now() - started) / 1000);
    time.textContent = seconds >= 3 ? 'Aguardando há ' + seconds + ' s' : '';
  }, 1000);
  if (!pluginLoading.open) pluginLoading.showModal();
}

function hidePluginLoading() {
  clearInterval(pluginLoadingTimer);
  if (pluginLoading.open) pluginLoading.close();
}

async function openInstrument(kind, recentPath) {
  pluginButton.disabled = recentPlugins.disabled = editPlugin.disabled = true;
  try {
    const path = kind ? await api.choose(kind) : recentPath;
    if (kind && !path) return;
    if (pluginDialog.open) pluginDialog.close();
    showPluginLoading(path);
    const state = path
      ? await api.request('plugin', { path, openEditor: true })
      : await api.request('editor');
    showLoadedPlugin(state);
    if (path) await refreshRecentPlugins();
    if (!state.editorOpen && state.status) showMapError(state.status);
  } catch (error) {
    if (pluginDialog.open) pluginDialog.close();
    showMapError(error.message);
  } finally {
    hidePluginLoading();
    pluginButton.disabled = recentPlugins.disabled = false;
    editPlugin.disabled = !loadedPlugin;
  }
}

// "Reabrir editor" fica ao lado de "Abrir plugin" e apagado até haver um plugin carregado.
let loadedPlugin = '';
function showLoadedPlugin(state) {
  loadedPlugin = state?.plugin || '';
  if (loadedPlugin) pluginButton.title = loadedPlugin;
  editPlugin.disabled = !loadedPlugin;
  editPlugin.title = loadedPlugin ? 'Reabrir o editor de ' + loadedPlugin : 'Abra um plugin primeiro';
}
api.request('state').then(showLoadedPlugin).catch(() => {});

byId('choosePluginFile').addEventListener('click', () => openInstrument('plugin'));
byId('choosePluginBundle').addEventListener('click', () => openInstrument('pluginBundle'));

// Lista de instrumentos instalados (VST3 no Mac e no Windows, AU no Mac).
// Os botões de procurar continuam para plugins fora das pastas padrão.
document.body.classList.toggle('platform-darwin', api.platform === 'darwin');
const installedPlugins = byId('installedPlugins');
const openInstalled = byId('openInstalledPlugin');
const refreshButton = byId('refreshPlugins');
if (api.platform === 'darwin') {
  byId('choosePluginFile').textContent = 'Procurar VST3 ou AU';
  byId('choosePluginBundle').hidden = true;
}

async function loadInstalledPlugins(refresh) {
  refreshButton.disabled = openInstalled.disabled = true;
  installedPlugins.replaceChildren(new Option(refresh ? 'Procurando instrumentos de novo…' : 'Procurando instrumentos…', ''));
  installedPlugins.options[0].disabled = true;
  try {
    const plugins = await api.installedPlugins(refresh);
    const names = new Map();
    for (const { name } of plugins) names.set(name, (names.get(name) ?? 0) + 1);
    installedPlugins.replaceChildren(...plugins.map(plugin => {
      const vendor = plugin.vendor && names.get(plugin.name) > 1 ? ' · ' + plugin.vendor : '';
      const option = new Option(plugin.name + vendor + '  (' + plugin.format + ')', plugin.path);
      option.title = plugin.path;
      return option;
    }));
    if (!plugins.length) {
      const empty = new Option('Nenhum instrumento encontrado nas pastas padrão', '');
      empty.disabled = true;
      installedPlugins.append(empty);
    }
  } catch (error) {
    installedPlugins.replaceChildren(new Option('Não foi possível listar os plugins', ''));
    showMapError(error.message);
  } finally {
    refreshButton.disabled = false;
    openInstalled.disabled = !installedPlugins.value;
  }
}

pluginButton.addEventListener('click', () => loadInstalledPlugins(false));
refreshButton.addEventListener('click', () => loadInstalledPlugins(true));
installedPlugins.addEventListener('change', () => { openInstalled.disabled = !installedPlugins.value; });
installedPlugins.addEventListener('dblclick', () => { if (installedPlugins.value) openInstrument(undefined, installedPlugins.value); });
openInstalled.addEventListener('click', () => {
  if (installedPlugins.value) openInstrument(undefined, installedPlugins.value);
});
editPlugin.addEventListener('click', () => openInstrument());
recentPlugins.addEventListener('change', () => {
  const path = recentPlugins.value;
  recentPlugins.value = '';
  if (path) openInstrument(undefined, path);
});
refreshRecentPlugins().catch(error => showMapError(error.message));

new ResizeObserver(draw).observe(piano);

async function poll() {
  if (polling || gesture || sounding >= 0) return;
  polling = true;
  try { await act(''); } finally { polling = false; }
}
poll();
setInterval(poll, 650);
