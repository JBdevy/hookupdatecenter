'use strict';

(() => {
  const get = id => document.getElementById(id);
  const api = window.bronze;
  const editor = get('sampleEditor');
  const workspace = get('mapWorkspace');
  const toggle = get('toggleSamples');
  const list = get('sampleLayers');
  const all = get('selectAllLayers');
  const captureNames = get('captureNames');
  const captureMode = get('captureMode');
  const bankName = get('bankName');
  const samplePrefix = get('samplePrefix');
  const startCapture = get('recordSamples');
  const exportSamples = get('exportSamples');
  const exportDialog = get('exportDialog');
  const exportFormats = get('exportFormats');
  const canvas = get('sampleWave');
  const context = canvas.getContext('2d');
  const playhead = get('playhead');
  const zoomPanel = get('loopZoom');
  const zoomPoints = get('zoomPoints');
  const zoomCanvas = get('loopZoomCanvas');
  const zoomContext = zoomCanvas.getContext('2d');
  const status = get('sampleStatus');
  const progress = get('sampleProgress');
  const percent = get('samplePercent');
  const cancel = get('cancelSampleWork');
  const checked = new Set();
  const time = new Intl.NumberFormat('pt-BR', { maximumFractionDigits: 2 });
  let state;
  let audio;
  let waveKey;
  let zoomKey;
  let zoom;
  let activePoint = 'start';
  let rowsKey;
  let formKey;
  let anchor = -1;
  let drag;
  let running = false;
  let reading = false;
  let operation = '';
  let autoPlay = false;
  let stateVersion = 0;
  let cursorClock;
  let cursorWidth = 0;
  let cursorAnimation = 0;

  const focused = () => state?.samples[state.selected];
  const duration = frame => time.format(frame / audio.rate) + ' s';
  const endLimit = () => Math.min(audio.sustain, audio.endFrame - 8);
  const clamp = (n, low, high) => Math.max(low, Math.min(high, n));
  const xFor = (frame, width) => 9 + (width - 18) * frame / audio.frames;

  toggle.addEventListener('click', () => {
    editor.hidden = !editor.hidden;
    workspace.classList.toggle('with-samples', !editor.hidden);
    toggle.setAttribute('aria-expanded', String(!editor.hidden));
    paintCursor();
  });

  function cursorFrame(now) {
    const { frame, playing, repeatStart, repeatEnd, time: anchoredAt } = cursorClock;
    const elapsed = playing ? Math.max(0, now - anchoredAt) * audio.rate / 1000 : 0;
    const predicted = Math.max(0, frame) + elapsed;
    if (repeatStart >= 0 && repeatEnd > repeatStart && predicted >= repeatEnd)
      return repeatStart + (predicted - repeatStart) % (repeatEnd - repeatStart);
    return Math.min(audio.endFrame - 1, predicted);
  }

  function syncCursor(transport, reset) {
    const now = performance.now();
    if (!reset && audio && cursorClock?.playing && transport.playing &&
        cursorClock.repeatStart === transport.repeatStart && cursorClock.repeatEnd === transport.repeatEnd) {
      const predicted = cursorFrame(now);
      const drift = Math.abs(transport.frame - predicted);
      const loopLength = transport.repeatEnd - transport.repeatStart;
      const wraps = loopLength > 0 && predicted >= transport.repeatStart && transport.frame >= transport.repeatStart;
      const distance = wraps ? Math.min(drift, Math.abs(loopLength - drift)) : drift;
      if (distance <= audio.rate * 0.025) return;
    }
    cursorClock = { ...transport, time: now };
  }

  function paintCursor(now = performance.now()) {
    const visible = Boolean(audio && cursorClock && cursorWidth > 18 && !editor.hidden);
    playhead.hidden = !visible;
    if (!visible) return;
    const frame = drag?.frame ?? cursorFrame(now);
    playhead.style.transform = 'translateX(' + ((cursorWidth - 18) * frame / audio.frames) + 'px)';
    if (cursorClock.playing && !cursorAnimation && !document.hidden) {
      cursorAnimation = requestAnimationFrame(at => {
        cursorAnimation = 0;
        paintCursor(at);
      });
    }
  }

  function draw() {
    const { width, height } = canvas.getBoundingClientRect();
    cursorWidth = width;
    paintCursor();
    if (!width || !height) return;
    const scale = window.devicePixelRatio || 1;
    if (canvas.width !== Math.round(width * scale) || canvas.height !== Math.round(height * scale)) {
      canvas.width = Math.round(width * scale);
      canvas.height = Math.round(height * scale);
    }
    context.setTransform(scale, 0, 0, scale, 0, 0);
    context.clearRect(0, 0, width, height);
    if (!audio || !focused()) return;

    const top = 20;
    const bottom = height - 20;
    const x = frame => xFor(frame, width);
    const start = drag?.start ?? focused().loopStart;
    const end = drag?.end ?? focused().loopEnd;
    const sampleEnd = drag?.marker === 'sampleEnd' ? drag.endFrame : audio.endFrame;
    const looped = start >= 0 && end > start;
    if (looped) {
      context.fillStyle = '#ff8a2b26';
      context.fillRect(x(start), top, x(end) - x(start), bottom - top);
    }
    context.font = '10px Inter';
    for (let tick = 0; tick <= 4; ++tick) {
      const frame = audio.frames * tick / 4;
      const at = x(frame);
      context.fillStyle = '#1a2433';
      context.fillRect(at, top, 1, bottom - top);
      context.fillStyle = '#8a97ab';
      context.textAlign = tick === 0 ? 'left' : tick === 4 ? 'right' : 'center';
      context.fillText(duration(frame), at, height - 6);
    }

    const band = (bottom - top) / audio.peaks.length;
    audio.peaks.forEach((peaks, channel) => {
      const center = top + (channel + 0.5) * band;
      context.fillStyle = '#2a3546';
      context.fillRect(9, center, width - 18, 1);
      context.strokeStyle = channel === 0 ? '#ff9a45' : '#4be3ff';
      context.beginPath();
      for (let i = 0; i < peaks.length; i += 2) {
        const at = x(audio.frames * (i + 1) / peaks.length);
        context.moveTo(at, center - peaks[i + 1] / 32768 * band * 0.47);
        context.lineTo(at, center - peaks[i] / 32768 * band * 0.47 + 0.5);
      }
      context.stroke();
    });

    const endX = x(sampleEnd);
    context.fillStyle = '#080b1199';
    context.fillRect(endX, top, Math.max(0, x(audio.frames) - endX), bottom - top);
    context.strokeStyle = '#ff5d73';
    context.lineWidth = 1.5;
    context.beginPath();
    context.moveTo(endX, top);
    context.lineTo(endX, bottom);
    context.stroke();
    context.fillStyle = '#ff5d73';
    context.fillRect(endX - 3, bottom - 4, 7, 5);
    context.font = '650 9px Inter';
    context.textAlign = 'left';
    const endLabel = 'FIM';
    const endLabelWidth = context.measureText(endLabel).width;
    context.fillText(endLabel, clamp(endX + 5, 4, width - 4 - endLabelWidth), top - 7);

    if (looped) {
      for (const [frame, label, color, isStart] of [
        [start, 'INÍCIO LOOP', '#ffb067', true], [end, 'FIM LOOP', '#5eeaff', false]
      ]) {
        const at = x(frame);
        context.fillStyle = color;
        context.fillRect(at - 0.5, 13, 1, bottom - 13);
        context.fillRect(at - 2, 14, 4, 5);
        context.textAlign = isStart ? 'right' : 'left';
        context.font = '650 9px Inter';
        const labelWidth = context.measureText(label).width;
        const textX = clamp(at + (isStart ? -4 : 4),
          isStart ? 4 + labelWidth : 4, isStart ? width - 4 : width - 4 - labelWidth);
        context.fillText(label, textX, 11);
      }
    }
    drawZoom();
  }

  function drawZoom() {
    const { width, height } = zoomCanvas.getBoundingClientRect();
    if (!width || !height) return;
    const scale = window.devicePixelRatio || 1;
    if (zoomCanvas.width !== Math.round(width * scale) || zoomCanvas.height !== Math.round(height * scale)) {
      zoomCanvas.width = Math.round(width * scale);
      zoomCanvas.height = Math.round(height * scale);
    }
    zoomContext.setTransform(scale, 0, 0, scale, 0, 0);
    zoomContext.clearRect(0, 0, width, height);
    if (!zoom?.points.length) return;

    const middle = width / 2;
    const band = (height - 4) / zoom.points[0].channels.length;
    const pixelsPerFrame = (width - 12) / (zoom.radius * 2);
    zoomContext.fillStyle = '#2f3c50';
    zoomContext.fillRect(middle, 1, 1, height - 2);
    for (const [index, point] of zoom.points.entries()) {
      const marker = index === 0 ? 'start' : 'end';
      const center = drag?.[marker] ?? point.frame;
      zoomContext.strokeStyle = marker === 'start' ? '#ffb067' : '#5eeaff';
      zoomContext.lineWidth = marker === activePoint ? 1.3 : 1;
      zoomContext.globalAlpha = marker === activePoint ? 1 : 0.72;
      point.channels.forEach((pcm, channel) => {
        const centerY = 2 + (channel + 0.5) * band;
        const left = Math.max(0, center - zoom.radius - point.first);
        const right = Math.min(pcm.length, center + zoom.radius - point.first + 1);
        zoomContext.beginPath();
        for (let i = left; i < right; i++) {
          const x = middle + (point.first + i - center) * pixelsPerFrame;
          const y = centerY - pcm[i] / 32768 * (band * 0.47);
          if (i === left) zoomContext.moveTo(x, y);
          else zoomContext.lineTo(x, y);
        }
        zoomContext.stroke();
      });
    }
    zoomContext.globalAlpha = 1;
  }

  async function updateZoom() {
    const sample = focused();
    const key = sample?.loop ? [waveKey, sample.loopStart, sample.loopEnd].join(':') : '';
    zoomPanel.hidden = !key;
    if (key === zoomKey) return;
    zoomKey = key;
    zoom = null;
    drawZoom();
    if (!key) return;
    try {
      const detail = await api.request('loopDetail');
      if (zoomKey !== key) return;
      zoom = detail;
      drawZoom();
    } catch (error) {
      if (zoomKey === key) zoomKey = undefined;
      throw error;
    }
  }

  function renderRows() {
    for (const item of list.children) {
      const row = Number(item.dataset.row);
      const selected = checked.has(row);
      item.classList.toggle('checked', selected);
      item.classList.toggle('focused', row === state?.selected);
      item.querySelector('input').checked = selected;
      if (row === state?.selected) item.querySelector('button').setAttribute('aria-current', 'true');
      else item.querySelector('button').removeAttribute('aria-current');
    }
    all.checked = Boolean(state?.samples.length && checked.size === state.samples.length);
    all.indeterminate = checked.size > 0 && !all.checked;
  }

  function renderControls() {
    const busy = Boolean(state?.busy);
    const disabled = busy || running;
    const sample = focused();
    startCapture.disabled = disabled || !state?.plugin || !(Number(document.body.dataset.samples) > 0);
    exportSamples.disabled = disabled || !state?.samples.length;
    get('detectLoops').disabled = disabled || checked.size === 0;
    get('detectLoops').title = checked.size > 1 ? 'Detectar loops em ' + checked.size + ' amostras' : 'Detectar loops na amostra marcada';
    all.disabled = disabled || !state?.samples.length;
    list.inert = busy;
    get('samplePlay').disabled = disabled || !sample;
    get('samplePlay').textContent = state?.transport.playing ? '■ Stop' : '▶ Play';
    get('sampleAutoPlay').setAttribute('aria-pressed', String(autoPlay));
    get('sampleAutoPlay').classList.toggle('highlight', autoPlay);
    get('clearSampleLoop').disabled = disabled || ![...checked].some(row => state?.samples[row]?.loop);
    // O campo de avisos fica sempre visível e com a mesma altura; só a barra e o
    // Cancelar somem (sem sair do lugar) quando não há operação.
    get('sampleFeedback').classList.toggle('is-idle', !busy);
    cancel.disabled = !busy;
    progress.value = state?.progress ?? 0;
    percent.textContent = Math.floor(progress.value * 100) + '%';
  }

  // Notes when the wave or its loop points change, so the wave is redrawn.
  function syncFields() {
    const sample = focused();
    formKey = [waveKey, sample?.loopStart, sample?.loopEnd].join('/');
  }

  async function updateWave() {
    const key = focused() ? state.revision + ':' + state.selected + ':' + focused().endFrame : '';
    const waveChanged = key !== waveKey;
    if (waveChanged) {
      waveKey = key;
      audio = null;
      drag = null;
      get('sampleWaveEmpty').hidden = Boolean(key);
      get('sampleDetails').textContent = '';
      draw();
      if (key) {
        try {
          const waveform = await api.request('wave');
          if (waveKey !== key) return;
          audio = waveform;
        } catch (error) {
          if (key === waveKey) waveKey = undefined;
          throw error;
        }
      }
      if (audio) {
        const length = audio.endFrame < audio.frames
          ? duration(audio.endFrame) + ' / ' + duration(audio.frames)
          : duration(audio.frames);
        get('sampleDetails').textContent = length + ' · ' + (audio.peaks.length === 1 ? 'Mono' : 'Estéreo');
      }
    }
    const previousForm = formKey;
    syncFields();
    if (waveChanged || previousForm !== formKey) draw();
    else paintCursor();
    await updateZoom();
    renderControls();
  }

  function reflect(next, resetCursor = false) {
    if (!next?.samples || !next.transport) return;
    const revisionChanged = state?.revision !== next.revision;
    const focusChanged = state?.selected !== next.selected;
    state = next;
    syncCursor(next.transport, resetCursor || revisionChanged || focusChanged);
    if (revisionChanged) {
      checked.clear();
      if (state.selected >= 0) checked.add(state.selected);
      anchor = state.selected;
    }
    const key = state.revision + ':' + state.samples.map(sample => Number(sample.loop)).join('');
    const rowsChanged = rowsKey !== key;
    if (rowsChanged) {
      rowsKey = key;
      const fragment = document.createDocumentFragment();
      state.samples.forEach((sample, row) => {
        const item = document.createElement('li');
        item.dataset.row = row;
        const checkbox = document.createElement('input');
        checkbox.type = 'checkbox';
        checkbox.setAttribute('aria-label', 'Selecionar ' + sample.note + ' · V' + sample.velocity);
        const button = document.createElement('button');
        button.type = 'button';
        const note = sample.note + ' · V' + sample.velocity;
        button.title = note + ' (' + sample.velocityLow + '–' + sample.velocityHigh + ')';
        if (state.samplePrefix) {
          button.className = 'named-sample';
          const text = document.createElement('span');
          text.className = 'sample-layer-text';
          const name = document.createElement('span');
          name.textContent = state.samplePrefix;
          const metadata = document.createElement('small');
          metadata.textContent = note;
          text.append(name, metadata);
          button.append(text);
          button.title = state.samplePrefix + ' · ' + button.title;
        } else {
          button.append(document.createTextNode(note));
        }
        if (sample.loop) {
          const badge = document.createElement('span');
          badge.className = 'loop-active';
          badge.textContent = '↻';
          badge.title = 'Loop ativo';
          button.append(badge);
        }
        item.append(checkbox, button);
        fragment.append(item);
      });
      list.replaceChildren(fragment);
    }
    get('layersEmpty').hidden = state.samples.length > 0;
    get('capturedCount').hidden = !state.samples.length;
    get('capturedCount').textContent = state.samples.length;
    get('sampleName').textContent = focused() ? focused().note + ' · V' + focused().velocity : 'Forma de onda';
    if (operation) {
      const text = state.capturing && state.captureNote
        ? 'Sampleando ' + state.captureNote + ' · V' + state.captureVelocity
        : state.status;
      setStatus(text, Boolean(state.statusAlert) && !state.capturing);
      if (operation === 'capture' || operation === 'export') updateCaptureWait();
      if (!state.busy) {
        if (operation === 'export' && state.lastExport && /^Exportação concluída/.test(state.status)) {
          get('exportDonePath').textContent = state.lastExport;
          get('exportDonePath').title = state.lastExport;
          if (!get('exportDone').open) get('exportDone').showModal();
        }
        operation = '';
      }
    }
    if (rowsChanged || focusChanged) renderRows();
    renderControls();
  }

  // The band above the map turns red only for alerts (errors and warnings).
  function setStatus(text, alert = false) {
    if (status.textContent !== text) status.textContent = text;
    get('sampleFeedback').classList.toggle('is-alert', alert);
  }

  function report(error) {
    setStatus(error.message.replace(/^Error invoking remote method '[^']+': (?:Error: )?/, ''), true);
    renderControls();
  }

  async function run(method, args) {
    if (running) return;
    running = true;
    ++stateVersion;
    renderControls();
    try {
      const next = await api.request(method, args);
      if (['capture', 'detect', 'export'].includes(method)) operation = method;
      if (method === 'play' && !next.transport.playing) setStatus(next.status, Boolean(next.statusAlert));
      if (method === 'removeLoop') setStatus(next.status, Boolean(next.statusAlert));
      reflect(next, true);
      await updateWave();
    } catch (error) {
      if ((method === 'capture' || method === 'export') && captureWait.open) captureWait.close();
      report(error);
    } finally {
      running = false;
      renderControls();
    }
  }

  async function focusSample(row, playOnSame = false) {
    const changed = row !== state.selected;
    if (changed) await run('select', { row });
    if ((changed || playOnSame) && autoPlay && state.selected === row && !state.transport.playing)
      await run('play');
  }

  function select(row, event) {
    if (state.busy || running) return;
    if (event.shiftKey && anchor >= 0) {
      if (!event.ctrlKey && !event.metaKey) checked.clear();
      for (let i = Math.min(anchor, row); i <= Math.max(anchor, row); ++i) checked.add(i);
    } else {
      if (!event.ctrlKey && !event.metaKey) checked.clear();
      if (checked.has(row)) checked.delete(row);
      else checked.add(row);
      anchor = row;
    }
    renderRows();
    renderControls();
    void focusSample(row, true);
  }

  list.addEventListener('keydown', event => {
    if (!['ArrowUp', 'ArrowDown'].includes(event.key) || state?.busy || running || !state?.samples.length)
      return;
    const item = event.target.closest('li');
    if (!item && event.target !== list) return;
    const current = item ? Number(item.dataset.row) : state.selected;
    const direction = event.key === 'ArrowDown' ? 1 : -1;
    const row = current < 0 ? 0 : clamp(current + direction, 0, state.samples.length - 1);
    event.preventDefault();
    if (row === current) return;
    list.children[row]?.querySelector('button')?.focus();
    select(row, { shiftKey: event.shiftKey, ctrlKey: false, metaKey: false });
  });

  list.addEventListener('click', event => {
    const row = event.target.closest('li');
    if (row && event.target.closest('button')) select(Number(row.dataset.row), event);
  });
  list.addEventListener('change', event => {
    const row = Number(event.target.closest('li').dataset.row);
    if (event.target.checked) checked.add(row);
    else checked.delete(row);
    anchor = row;
    renderRows();
    renderControls();
    void focusSample(row);
  });
  all.addEventListener('change', () => {
    checked.clear();
    if (all.checked) state.samples.forEach((_, row) => checked.add(row));
    renderRows();
    renderControls();
  });

  startCapture.addEventListener('click', () => {
    bankName.value = (state.sampleName || state.plugin).slice(0, bankName.maxLength);
    samplePrefix.value = (state.samplePrefix || state.plugin).slice(0, samplePrefix.maxLength);
    captureNames.showModal();
    bankName.select();
  });
  get('closeCaptureNames').addEventListener('click', () => captureNames.close());
  for (const input of [bankName, samplePrefix])
    input.addEventListener('input', () => input.setCustomValidity(''));
  get('captureNamesForm').addEventListener('submit', event => {
    event.preventDefault();
    for (const input of [bankName, samplePrefix]) {
      if (!input.value.trim()) {
        input.setCustomValidity('Preencha este nome.');
        input.reportValidity();
        return;
      }
    }
    captureNames.close();
    captureMode.showModal();
  });
  get('backToCaptureNames').addEventListener('click', () => {
    captureMode.close();
    captureNames.showModal();
  });
  // Janela "Aguarde" durante a captura e a exportação: modal, bloqueia o resto
  // da interface para ninguém mexer em nada enquanto o trabalho não termina.
  const captureWait = get('captureWait');
  captureWait.addEventListener('cancel', event => event.preventDefault());
  get('captureWaitCancel').addEventListener('click', () => {
    get('captureWaitCancel').disabled = true;
    get('captureWaitNote').textContent = 'Cancelando…';
    api.request('cancel').catch(report);
  });
  function updateCaptureWait() {
    if (state?.busy) {
      if (operation === 'export')
        get('captureWaitNote').textContent = 'Exportando…';
      else if (state.capturing && state.captureNote)
        get('captureWaitNote').textContent = 'Sampleando ' + state.captureNote + ' · V' + state.captureVelocity;
      get('captureWaitProgress').value = state.progress ?? 0;
      get('captureWaitPercent').textContent = Math.floor((state.progress ?? 0) * 100) + '%';
    } else if (captureWait.open) {
      captureWait.close();
    }
  }
  function showWait(note) {
    get('captureWaitNote').textContent = note;
    get('captureWaitProgress').value = 0;
    get('captureWaitPercent').textContent = '0%';
    get('captureWaitCancel').disabled = false;
    if (!captureWait.open) captureWait.showModal();
  }
  function beginCapture(realtime) {
    captureMode.close();
    showWait('Preparando…');
    run('capture', { sampleName: bankName.value.trim(), samplePrefix: samplePrefix.value.trim(), realtime });
  }
  get('captureFast').addEventListener('click', () => beginCapture(false));
  get('captureRealtime').addEventListener('click', () => beginCapture(true));
  exportSamples.addEventListener('click', () => {
    for (const button of exportFormats.children)
      button.classList.toggle('highlight', Number(button.dataset.format) === state.settings.format);
    exportDialog.showModal();
  });
  get('closeExport').addEventListener('click', () => exportDialog.close());
  get('exportDoneOk').addEventListener('click', () => get('exportDone').close());
  exportFormats.addEventListener('click', async event => {
    const button = event.target.closest('button[data-format]');
    if (!button) return;
    const format = Number(button.dataset.format);
    exportDialog.close();
    try {
      const folder = await api.choose('folder');
      if (!folder || running) return;
      showWait('Exportando…');
      await run('export', { folder, format });
    } catch (error) {
      report(error);
    }
  });
  get('detectLoops').addEventListener('click', () => run('detect', { rows: [...checked] }));
  get('samplePlay').addEventListener('click', () => run(state.transport.playing ? 'stop' : 'play'));
  get('sampleAutoPlay').addEventListener('click', () => {
    autoPlay = !autoPlay;
    renderControls();
  });
  get('clearSampleLoop').addEventListener('click', () => run('removeLoop', { rows: [...checked] }));
  cancel.addEventListener('click', () => run('cancel'));

  function frameAt(x) {
    return Math.round((x - 9) * audio.frames / (canvas.clientWidth - 18));
  }
  const seekFrame = frame => clamp(frame, 0, audio.endFrame - 1);
  const nearMarker = (event, frame) => event.offsetY <= 22
    && Math.abs(event.offsetX - xFor(frame, canvas.clientWidth)) <= 12;
  const nearSampleEnd = (event, frame) =>
    Math.abs(event.offsetX - xFor(frame, canvas.clientWidth)) <= 10;

  canvas.addEventListener('pointerdown', event => {
    const sample = focused();
    if (event.button !== 0 || !audio || !sample || state.busy || running) return;
    if (nearSampleEnd(event, audio.endFrame)) {
      drag = { marker: 'sampleEnd', endFrame: audio.endFrame };
    } else if (event.shiftKey && endLimit() >= 40) {
      const frame = clamp(frameAt(event.offsetX), 8, endLimit());
      drag = { origin: frame, start: frame, end: frame };
    } else if (sample.loop && [sample.loopStart, sample.loopEnd].some(frame => nearMarker(event, frame))) {
      const toStart = Math.abs(event.offsetX - xFor(sample.loopStart, canvas.clientWidth));
      const toEnd = Math.abs(event.offsetX - xFor(sample.loopEnd, canvas.clientWidth));
      drag = { marker: toStart <= toEnd ? 'start' : 'end', start: sample.loopStart, end: sample.loopEnd };
    } else {
      drag = { frame: seekFrame(frameAt(event.offsetX)) };
    }
    canvas.setPointerCapture(event.pointerId);
    draw();
  });
  canvas.addEventListener('pointermove', event => {
    if (!audio) return;
    if (!drag) {
      const sample = focused();
      const overSampleEnd = nearSampleEnd(event, audio.endFrame);
      const overMarker = sample?.loop && [sample.loopStart, sample.loopEnd].some(frame => nearMarker(event, frame));
      canvas.style.cursor = overSampleEnd || overMarker ? 'ew-resize' : 'crosshair';
      return;
    }
    if (drag.marker === 'sampleEnd')
      drag.endFrame = clamp(frameAt(event.offsetX), Math.min(32, audio.frames), audio.frames);
    else if (drag.frame !== undefined) drag.frame = seekFrame(frameAt(event.offsetX));
    else if (drag.marker === 'start') drag.start = clamp(frameAt(event.offsetX), 8, drag.end - 32);
    else if (drag.marker === 'end') drag.end = clamp(frameAt(event.offsetX), drag.start + 32, endLimit());
    else {
      const frame = clamp(frameAt(event.offsetX), 8, endLimit());
      drag.start = Math.min(frame, drag.origin);
      drag.end = Math.max(frame, drag.origin);
    }
    draw();
  });
  canvas.addEventListener('pointerup', () => {
    if (!drag) return;
    const { frame, start, end, marker, endFrame } = drag;
    drag = null;
    if (marker === 'sampleEnd') run('setSampleEnd', { frame: endFrame });
    else if (frame !== undefined) run('seek', { frame });
    else if (end - start >= 32) run('setLoop', { start, end });
    draw();
  });
  canvas.addEventListener('pointercancel', () => { drag = null; draw(); });
  canvas.addEventListener('keydown', event => {
    if (!audio || running || state.busy || !['ArrowLeft', 'ArrowRight'].includes(event.key)) return;
    const direction = event.key === 'ArrowRight' ? 1 : -1;
    const step = Math.round(audio.rate * (event.shiftKey ? 0.5 : 0.05));
    event.preventDefault();
    run('seek', { frame: seekFrame(Math.max(0, state.transport.frame) + direction * step) });
  });
  zoomPoints.addEventListener('click', event => {
    const button = event.target.closest('button[data-point]');
    if (!button) return;
    activePoint = button.dataset.point;
    for (const entry of zoomPoints.children)
      entry.setAttribute('aria-pressed', String(entry === button));
    zoomCanvas.focus();
    drawZoom();
  });

  function zoomOffset(start, end, point, amount) {
    return {
      start: point === 'start' ? clamp(start + amount, 8, end - 32) : start,
      end: point === 'end' ? clamp(end + amount, start + 32, endLimit()) : end
    };
  }

  zoomCanvas.addEventListener('pointerdown', event => {
    if (!zoom || !audio || drag || state.busy || running || event.button !== 0) return;
    const { loopStart: start, loopEnd: end } = focused();
    drag = { zoomX: event.clientX, marker: activePoint, originalStart: start, originalEnd: end, start, end };
    zoomCanvas.setPointerCapture(event.pointerId);
  });
  zoomCanvas.addEventListener('pointermove', event => {
    if (drag?.zoomX === undefined || !zoom) return;
    const { zoomX, originalStart, originalEnd, marker } = drag;
    const framesPerPixel = zoom.radius * 2 / (zoomCanvas.clientWidth - 12);
    const offset = clamp(Math.round((event.clientX - zoomX) * framesPerPixel), -zoom.radius, zoom.radius);
    Object.assign(drag, zoomOffset(originalStart, originalEnd, marker, offset));
    draw();
  });
  zoomCanvas.addEventListener('pointerup', () => {
    if (drag?.zoomX === undefined) return;
    const { start, end, originalStart, originalEnd } = drag;
    drag = null;
    if (start !== originalStart || end !== originalEnd) run('setLoop', { start, end });
    draw();
  });
  zoomCanvas.addEventListener('pointercancel', () => { drag = null; draw(); });
  zoomCanvas.addEventListener('keydown', event => {
    if (!zoom || !audio || running || state.busy || !['ArrowLeft', 'ArrowRight'].includes(event.key)) return;
    event.preventDefault();
    const direction = event.key === 'ArrowRight' ? 1 : -1;
    const { loopStart, loopEnd } = focused();
    run('setLoop', zoomOffset(loopStart, loopEnd, activePoint, direction * (event.shiftKey ? 16 : 1)));
  });
  new ResizeObserver(draw).observe(canvas);
  new ResizeObserver(drawZoom).observe(zoomCanvas);
  new MutationObserver(renderControls).observe(document.body, { attributeFilter: ['data-samples'] });

  async function poll() {
    if (reading || running || document.hidden) return;
    reading = true;
    const version = stateVersion;
    try {
      const next = await api.request('state');
      if (version !== stateVersion) return;
      reflect(next);
      await updateWave();
    } catch (error) {
      report(error);
    } finally {
      reading = false;
    }
  }
  poll();
  setInterval(poll, 240);
})();
