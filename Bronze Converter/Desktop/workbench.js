'use strict';

const byId = id => document.getElementById(id);
const api = window.bronze;
const settingsIds = ['low', 'high', 'step', 'velocities', 'hold', 'tail', 'rate', 'folder', 'name', 'format', 'realtime'];
const controls = ['browse', 'browseBundle', 'load', 'pluginPath', 'map', 'folderPicker', ...settingsIds];
const canvas = byId('wave');
const context = canvas.getContext('2d');
let current;
let audio;
let waveKey = '';
let rowKey = '';
let drag;
let reading = false;
let commandCount = 0;

function showStatus(text) {
  byId('status').textContent = text;
}

function report(error) {
  showStatus(error.message.replace(/^Error invoking remote method '[^']+': Error: /, ''));
}

function collect(ids) {
  return Object.fromEntries(ids.map(id => {
    const control = byId(id);
    const value = control.type === 'checkbox' ? control.checked
      : control.tagName === 'SELECT' ? Number(control.value) : control.value;
    return [id, value];
  }));
}

function formatTime(seconds) {
  return seconds.toFixed(2).replace('.', ',') + ' s';
}

function drawWave() {
  const { width, height } = canvas.getBoundingClientRect();
  if (!width || !height) return;
  const scale = window.devicePixelRatio;
  canvas.width = Math.round(width * scale);
  canvas.height = Math.round(height * scale);
  context.setTransform(scale, 0, 0, scale, 0, 0);
  context.clearRect(0, 0, width, height);
  if (!audio) return;

  const x = frame => 12 + frame / audio.frames * (width - 24);
  const start = drag?.start ?? audio.start;
  const end = drag?.end ?? audio.end;
  const band = (height - 35) / audio.peaks.length;
  if (start >= 0 && end > start) {
    context.fillStyle = '#d3a37430';
    context.fillRect(x(start), 8, x(end) - x(start), height - 31);
  }
  for (let i = 0; i <= 4; i++) {
    const at = x(i * audio.frames / 4);
    context.strokeStyle = '#373a30';
    context.beginPath();
    context.moveTo(at, 8);
    context.lineTo(at, height - 22);
    context.stroke();
    context.fillStyle = '#a9ab9e';
    context.font = '10px Inter';
    context.textAlign = i === 0 ? 'left' : i === 4 ? 'right' : 'center';
    context.fillText(formatTime(audio.frames / audio.rate * i / 4), at, height - 7);
  }
  audio.peaks.forEach((peaks, channel) => {
    const center = 9 + band * (channel + 0.5);
    context.strokeStyle = '#444539';
    context.beginPath();
    context.moveTo(12, center);
    context.lineTo(width - 12, center);
    context.stroke();
    context.strokeStyle = channel === 0 ? '#dfb083' : '#92c9a6';
    context.beginPath();
    for (let i = 0; i < peaks.length; i += 2) {
      const at = x(audio.frames * i / peaks.length);
      context.moveTo(at, center - peaks[i + 1] / 32768 * band * 0.48);
      context.lineTo(at, center - peaks[i] / 32768 * band * 0.48 + 1);
    }
    context.stroke();
  });
  if (start >= 0 && end > start) {
    for (const [point, label, colour] of [[start, 'INÍCIO', '#f1bf94'], [end, 'FIM', '#a5dac0']]) {
      const at = x(point);
      context.fillStyle = colour;
      context.fillRect(at - 0.5, 7, 1, height - 30);
      context.textAlign = label === 'INÍCIO' ? 'left' : 'right';
      context.font = 'bold 9px Inter';
      context.fillText(label, at + (label === 'INÍCIO' ? 4 : -4), 16);
    }
  }
}

async function updateWave(force) {
  const selected = current?.samples[current.selected];
  const key = selected ? [current.revision, current.selected, selected.loop].join(':') : '';
  if (!force && key === waveKey) return;
  waveKey = key;
  const result = selected ? await api.request('wave') : null;
  if (waveKey !== key) return;
  audio = result;
  byId('waveEmpty').hidden = Boolean(audio);
  for (const [id, value] of [['loopStart', audio?.start], ['loopEnd', audio?.end]]) {
    if (document.activeElement !== byId(id) || force) byId(id).value = value >= 0 ? value : '';
  }
  drawWave();
}

function reflect(state) {
  if (!state?.settings) return;
  current = state;
  for (const id of settingsIds) {
    const field = byId(id);
    if (field === document.activeElement) continue;
    if (field.type === 'checkbox') field.checked = state.settings[id];
    else field.value = state.settings[id];
  }
  if (document.activeElement !== byId('pluginPath')) byId('pluginPath').value = state.pluginPath;
  byId('pluginName').textContent = state.plugin || 'Nenhum plugin';
  byId('sampleSummary').textContent = state.samples.length + ' capturadas · ' + state.loops + ' loops';
  const newKey = [state.revision, state.selected, state.samples.map(s => Number(s.loop)).join('')].join(':');
  if (rowKey !== newKey) {
    rowKey = newKey;
    const body = byId('sampleRows');
    body.replaceChildren(...state.samples.map((sample, index) => {
      const tr = document.createElement('tr');
      tr.dataset.row = index;
      tr.tabIndex = 0;
      tr.classList.toggle('selected', index === state.selected);
      const cells = [sample.note + ' · ' + sample.midi, sample.low + '–' + sample.high,
        sample.velocity + '  (' + sample.velocityLow + '–' + sample.velocityHigh + ')', sample.loop ? 'Ativo' : '—'];
      for (const cell of cells) {
        const td = document.createElement('td');
        td.textContent = cell;
        if (cell === 'Ativo') td.className = 'has-loop';
        tr.append(td);
      }
      return tr;
    }));
  }
  for (const id of controls) byId(id).disabled = state.busy;
  for (const id of ['capture', 'editor']) byId(id).disabled = state.busy || !state.plugin;
  for (const id of ['play', 'stop', 'detect', 'removeLoop', 'loopStart', 'loopEnd', 'setLoop'])
    byId(id).disabled = state.busy || state.selected < 0;
  byId('export').disabled = state.busy || !state.samples.length;
  byId('reveal').disabled = state.busy || !state.lastExport;
  byId('cancel').disabled = !state.busy;
  byId('progress').hidden = !state.busy;
  byId('progress').value = state.progress;
  if (byId('status').textContent !== state.status) showStatus(state.status);
}

async function run(method, args, refreshWave = false) {
  if (method !== 'state') commandCount++;
  if (method === 'plugin') showStatus('Abrindo instrumento…');
  try {
    const state = await api.request(method, args);
    reflect(state);
    await updateWave(refreshWave);
    return state;
  } catch (error) {
    report(error);
    return null;
  } finally {
    if (method !== 'state') commandCount--;
  }
}

const handle = (id, callback) => byId(id).addEventListener('click', () => {
  Promise.resolve().then(callback).catch(report);
});
for (const id of settingsIds) byId(id).addEventListener('change', () => run('settings', collect([id])));
handle('map', () => api.openMap());
handle('load', () => run('plugin', { path: byId('pluginPath').value.trim() }));
byId('pluginPath').addEventListener('keydown', event => { if (event.key === 'Enter') byId('load').click(); });
for (const [id, kind] of [['browse', 'plugin'], ['browseBundle', 'pluginBundle']]) {
  handle(id, async () => {
    const path = await api.choose(kind);
    if (path) await run('plugin', { path });
  });
}
handle('folderPicker', async () => {
  const folder = await api.choose('folder');
  if (folder) await run('settings', { folder });
});
handle('capture', async () => {
  const mapping = await api.request('map');
  if (!mapping.zones.length) {
    await api.openMap();
    return;
  }
  await run('capture');
});
handle('export', () => run('export'));
for (const id of ['editor', 'cancel', 'reveal', 'play', 'stop', 'detect', 'removeLoop'])
  handle(id, () => run(id, {}, id === 'removeLoop'));
handle('setLoop', () => run('setLoop', { start: Number(byId('loopStart').value), end: Number(byId('loopEnd').value) }, true));
const rows = byId('sampleRows');
rows.addEventListener('click', event => {
  const row = event.target.closest('tr');
  if (row) run('select', { row: Number(row.dataset.row) }, true);
});
rows.addEventListener('dblclick', () => run('play'));
rows.addEventListener('keydown', event => {
  if (event.key === 'Enter') run('select', { row: Number(event.target.dataset.row) }, true);
});
const dropArea = byId('dropArea');
dropArea.addEventListener('dragover', event => { event.preventDefault(); dropArea.classList.add('dragging'); });
dropArea.addEventListener('dragleave', () => dropArea.classList.remove('dragging'));
dropArea.addEventListener('drop', event => {
  event.preventDefault();
  dropArea.classList.remove('dragging');
  const file = event.dataTransfer.files[0];
  if (file) run('plugin', { path: api.pathFor(file) });
});

canvas.addEventListener('pointerdown', event => {
  if (!audio || audio.start < 0 || current.busy) return;
  const x = frame => 12 + frame / audio.frames * (canvas.clientWidth - 24);
  const closest = Math.abs(event.offsetX - x(audio.start)) <= Math.abs(event.offsetX - x(audio.end)) ? 'start' : 'end';
  if (Math.abs(event.offsetX - x(audio[closest])) > 12) return;
  drag = { start: audio.start, end: audio.end, closest };
  canvas.setPointerCapture(event.pointerId);
});
canvas.addEventListener('pointermove', event => {
  if (!drag) return;
  const frame = Math.round((event.offsetX - 12) / (canvas.clientWidth - 24) * audio.frames);
  if (drag.closest === 'start') drag.start = Math.max(8, Math.min(frame, drag.end - 32));
  else drag.end = Math.min(audio.sustain, audio.frames - 8, Math.max(frame, drag.start + 32));
  drawWave();
});
canvas.addEventListener('pointerup', () => {
  if (!drag) return;
  const { start, end } = drag;
  drag = null;
  run('setLoop', { start, end }, true);
});
canvas.addEventListener('pointercancel', () => { drag = null; drawWave(); });
new ResizeObserver(drawWave).observe(canvas);

async function poll() {
  if (reading || commandCount) return;
  reading = true;
  try { await run('state'); } finally { reading = false; }
}
poll();
setInterval(poll, 650);
