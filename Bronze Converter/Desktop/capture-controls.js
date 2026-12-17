'use strict';

(() => {
  const find = id => document.getElementById(id);
  const knobs = [
    { id: 'captureGain', key: 'gain', output: 'gainValue', unit: 'dB', digits: 1 },
    { id: 'captureHold', key: 'hold', output: 'holdValue', unit: 's', digits: 2 },
    { id: 'captureRelease', key: 'tail', output: 'releaseValue', unit: 's', digits: 2 }
  ];
  const values = { gain: 0, hold: 2.5, tail: 0.75 };
  // Capture mode beside Samplear: Default (green), Noise (yellow), Damper (orange).
  // Noise records 2 s after the note off and Damper until the sound fades below -60 dB,
  // so Hold and Release are off.
  const modes = [
    { name: 'Default', tip: 'Default: grava até o fim do Hold e do Release ou até o áudio cair abaixo de −96 dBFS por 100 ms.' },
    { name: 'Noise', tip: 'Noise: grava só o som depois que a tecla é solta (ruído de soltura). A nota fica 2 s pressionada sem gravar e a captura dura 2 s a partir do note off. Hold e Release não são usados.' },
    { name: 'Damper', tip: 'Damper: grava o pedal sustain sendo pressionado (na 1ª tecla marcada) e sendo solto (na 2ª tecla marcada), cada um até o som ficar abaixo de -60 dB. Hold e Release não são usados.' }
  ];
  let mode = 0;
  const peaks = { Left: 0, Right: 0 };
  const clipUntil = { Left: 0, Right: 0 };
  const selectors = { rate: find('captureRate'), bits: find('captureBits'), channels: find('captureChannels'),
    format: find('outputFormat') };
  let engine = { rate: 44100, format: 1, bits: 16, channels: 2, busy: false };
  let editing = false;
  let commits = 0;
  let reading = false;

  const number = (value, options) => value.toLocaleString('pt-BR', options);
  const fixed = (value, digits) => number(value, { minimumFractionDigits: digits, maximumFractionDigits: digits });
  const seconds = value => fixed(value, 2) + ' s';

  function updateKnob(knob) {
    const input = find(knob.id);
    const value = values[knob.key];
    const fraction = (value - Number(input.min)) / (Number(input.max) - Number(input.min));
    input.parentElement.style.setProperty('--angle', (-135 + 270 * fraction) + 'deg');
    const label = (knob.key === 'gain' && value > 0 ? '+' : '') + fixed(value, knob.digits) + ' ' + knob.unit;
    find(knob.output).textContent = label;
    input.setAttribute('aria-valuetext', label);
  }

  function updateEstimates() {
    if (mode === 1) {
      find('wavDuration').textContent = seconds(2);
      find('wavDuration').title = '2 s gravados a partir do note off';
      find('exportSize').textContent = '—';
      return;
    }
    if (mode !== 0) {
      // The length depends on the sound itself (until -60 dB).
      find('wavDuration').textContent = 'até -60 dB';
      find('wavDuration').title = 'Cada captura termina quando o som fica abaixo de -60 dB';
      find('exportSize').textContent = '—';
      return;
    }
    const { rate, channels, format, bits } = engine;
    const frames = Math.round(values.hold * rate) + Math.round(values.tail * rate);
    const samples = Number(document.body.dataset.samples) || 0;
    const pcm = frames * channels * (bits / 8);
    const wave = format !== 3 ? samples * (pcm + 112) : 0;
    const sf2 = [1, 3, 5, 7].includes(format) && samples > 0
      ? 550 + samples * (pcm + channels * (166 + (bits === 24 ? 46 : 0))) : 0;
    const bytes = wave + sf2;
    find('wavDuration').textContent = 'até ' + seconds(frames / rate);
    find('wavDuration').title = 'Máximo de ' + number(frames) + ' frames por canal';
    find('exportSize').textContent = bytes >= 1e9 ? fixed(bytes / 1e9, 2) + ' GB'
      : number(bytes / 1e6, { maximumFractionDigits: bytes < 1e6 ? 3 : 2 }) + ' MB';
  }

  async function commit(key, value) {
    commits++;
    try {
      await window.bronze.request('settings', { [key]: value });
    } catch (error) {
      showMapError(error.message);
    } finally {
      commits--;
    }
  }

  for (const [key, select] of Object.entries(selectors)) {
    select.addEventListener('change', () => {
      engine[key] = Number(select.value);
      updateEstimates();
      commit(key, engine[key]);
    });
  }

  const modeButton = find('captureModeButton');
  const timingKnob = key => key === 'hold' || key === 'tail';
  function showMode() {
    modeButton.dataset.mode = String(mode);
    modeButton.textContent = modes[mode].name;
    modeButton.title = modes[mode].tip;
    modeButton.setAttribute('aria-label', 'Modo de sampleamento: ' + modes[mode].name);
    for (const knob of knobs) {
      if (!timingKnob(knob.key)) continue;
      const input = find(knob.id);
      input.closest('.knob').classList.toggle('is-off', mode !== 0);
      input.disabled = mode !== 0 || engine.busy;
    }
    updateEstimates();
  }
  modeButton.addEventListener('click', () => {
    mode = (mode + 1) % modes.length;
    showMode();
    commit('mode', mode);
  });
  showMode();

  for (const knob of knobs) {
    const input = find(knob.id);
    const dial = input.parentElement;
    let drag;
    const refresh = () => {
      values[knob.key] = Number(input.value);
      updateKnob(knob);
      updateEstimates();
    };
    input.addEventListener('input', refresh);
    input.addEventListener('change', () => commit(knob.key, values[knob.key]));
    dial.addEventListener('pointerdown', event => {
      if (input.disabled || event.button !== 0) return;
      event.preventDefault();
      input.focus();
      drag = { id: event.pointerId, x: event.clientX, y: event.clientY, value: values[knob.key] };
      editing = true;
      dial.setPointerCapture(event.pointerId);
    });
    dial.addEventListener('pointermove', event => {
      if (!drag || drag.id !== event.pointerId) return;
      const min = Number(input.min);
      const max = Number(input.max);
      const step = Number(input.step);
      const movement = drag.y - event.clientY + event.clientX - drag.x;
      const raw = drag.value + movement * (max - min) / (event.shiftKey ? 2200 : 220);
      input.value = Math.min(max, Math.max(min, Math.round((raw - min) / step) * step + min)).toFixed(2);
      refresh();
    });
    const finish = () => {
      if (!drag) return;
      drag = null;
      editing = false;
      commit(knob.key, values[knob.key]);
    };
    dial.addEventListener('pointerup', finish);
    dial.addEventListener('pointercancel', finish);
    dial.addEventListener('lostpointercapture', finish);
    dial.addEventListener('dblclick', () => {
      if (input.disabled) return;
      input.value = input.defaultValue;
      refresh();
      commit(knob.key, values[knob.key]);
    });
  }

  // Preview: plays the chosen note with the current Hold and Release, exactly
  // as a capture would record it. Pressed while the engine is sounding it.
  const previewButton = find('notePreview');
  const previewNote = find('previewNote');
  const noteName = note => ['C', 'C♯', 'D', 'D♯', 'E', 'F', 'F♯', 'G', 'G♯', 'A', 'A♯', 'B'][note % 12] + (Math.floor(note / 12) - 2);
  // Note picker: one column per octave, side by side, so all 88 notes fit
  // without scrolling. The chosen note carries a check mark.
  const previewNotes = find('previewNotes');
  let chosenNote = 60;
  for (let octave = 1; octave <= 9; octave++) {
    const column = document.createElement('div');
    for (let step = 0; step < 12; step++) {
      const note = octave * 12 + step;
      const cell = document.createElement('button');
      cell.type = 'button';
      cell.style.gridRow = String(step + 1);
      if (note < 21 || note > 108) continue;
      cell.textContent = noteName(note);
      cell.dataset.note = note;
      cell.setAttribute('role', 'option');
      cell.classList.toggle('sharp', noteName(note).includes('♯'));
      column.append(cell);
    }
    previewNotes.append(column);
  }
  function showChosen() {
    previewNote.textContent = noteName(chosenNote);
    for (const cell of previewNotes.querySelectorAll('[data-note]'))
      cell.setAttribute('aria-selected', String(Number(cell.dataset.note) === chosenNote));
  }
  function closeNotes() {
    previewNotes.hidden = true;
    previewNote.setAttribute('aria-expanded', 'false');
  }
  previewNote.addEventListener('click', () => {
    if (!previewNotes.hidden) { closeNotes(); return; }
    previewNotes.hidden = false;
    previewNote.setAttribute('aria-expanded', 'true');
    const anchor = previewNote.getBoundingClientRect(), size = previewNotes.getBoundingClientRect();
    const left = Math.max(6, Math.min(anchor.left, window.innerWidth - size.width - 6));
    const below = anchor.bottom + 4, top = below + size.height > window.innerHeight - 6
      ? Math.max(6, anchor.top - size.height - 4) : below;
    previewNotes.style.left = left + 'px';
    previewNotes.style.top = top + 'px';
    previewNotes.querySelector('[aria-selected="true"]')?.focus();
  });
  previewNotes.addEventListener('click', event => {
    const cell = event.target.closest('[data-note]');
    if (!cell) return;
    chosenNote = Number(cell.dataset.note);
    showChosen();
    closeNotes();
    previewNote.focus();
    if (previewButton.getAttribute('aria-pressed') === 'true') setPreview(true);
  });
  document.addEventListener('pointerdown', event => {
    if (!previewNotes.hidden && !previewNotes.contains(event.target) && event.target !== previewNote) closeNotes();
  });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && !previewNotes.hidden) { closeNotes(); previewNote.focus(); }
  });
  window.addEventListener('resize', closeNotes);
  showChosen();
  let previewRequest = 0;
  const showPreview = playing => previewButton.setAttribute('aria-pressed', String(playing));
  async function setPreview(on) {
    const request = ++previewRequest;
    showPreview(on);
    try {
      if (on) await window.bronze.request('settings', { hold: values.hold, tail: values.tail });
      const playing = await window.bronze.request('notePreview', { on, note: chosenNote, velocity: 100 });
      if (request === previewRequest) showPreview(playing >= 0);
    } catch (error) {
      if (request === previewRequest) showPreview(false);
      showMapError(message(error));
    } finally {
      if (request === previewRequest) previewRequest = 0;
    }
  }
  previewButton.addEventListener('click', () => setPreview(previewButton.getAttribute('aria-pressed') !== 'true'));

  function showPeak(channel, next) {
    peaks[channel] = Math.max(next, peaks[channel] * 0.73);
    if (next >= 1) clipUntil[channel] = Date.now() + 420;
    const db = 20 * Math.log10(peaks[channel]);
    const meter = find('meter' + channel);
    meter.value = Math.max(0, Math.min(1, (db + 60) / 60));
    meter.classList.toggle('clip', Date.now() < clipUntil[channel]);
    find('level' + channel).textContent = db < -60 ? '−∞' : fixed(db, 1);
  }

  async function refresh() {
    if (reading || document.hidden) return;
    reading = true;
    try {
      const incomingEngine = await window.bronze.request('meter');
      showPeak('Left', incomingEngine.left);
      showPeak('Right', incomingEngine.right);
      if (!commits) engine = incomingEngine;
      for (const [key, select] of Object.entries(selectors)) {
        select.disabled = incomingEngine.busy;
        if (!commits && select.value !== String(engine[key])) select.value = engine[key];
      }
      modeButton.disabled = incomingEngine.busy;
      if (!commits && Number.isInteger(incomingEngine.mode) && incomingEngine.mode !== mode
          && incomingEngine.mode >= 0 && incomingEngine.mode < modes.length) {
        mode = incomingEngine.mode;
        showMode();
      }
      for (const knob of knobs) {
        const input = find(knob.id);
        input.disabled = incomingEngine.busy || (mode !== 0 && timingKnob(knob.key));
        if (editing || commits) continue;
        const incoming = Number(String(engine[knob.key]).replace(',', '.'));
        if (Number.isFinite(incoming) && incoming >= Number(input.min) && incoming <= Number(input.max)) {
          values[knob.key] = incoming;
          input.value = incoming;
          updateKnob(knob);
        }
      }
      find('saveBz').disabled = find('importBz').disabled = find('audioOutput').disabled = incomingEngine.busy;
      find('midiInput').disabled = incomingEngine.busy;
      previewButton.disabled = incomingEngine.busy;
      if (!previewRequest) showPreview(incomingEngine.preview >= 0);
      updateEstimates();
    } catch {
      showPeak('Left', 0);
      showPeak('Right', 0);
    } finally {
      reading = false;
    }
  }

  const audioDialog = find('audioDialog');
  const driver = find('audioDriver');
  const device = find('audioDevice');
  const audioStatus = find('audioStatus');
  const applyAudio = find('applyAudio');
  let outputs = [];
  let applyingAudio = false;

  function showDevices(activeDevice) {
    device.replaceChildren(...outputs.filter(output => output.driver === driver.value)
      .map(output => new Option(output.device, output.device)));
    if (activeDevice) device.value = activeDevice;
    if (device.selectedIndex < 0 && device.options.length) device.selectedIndex = 0;
    applyAudio.disabled = !device.value || applyingAudio;
  }

  const message = error => error.message.replace(/^Error invoking remote method '[^']+': (?:Error: )?/, '');
  find('audioOutput').addEventListener('click', async () => {
    audioDialog.showModal();
    audioStatus.textContent = 'Buscando saídas de áudio…';
    driver.disabled = device.disabled = applyAudio.disabled = true;
    try {
      const state = await window.bronze.request('audio');
      outputs = state.outputs;
      const drivers = [...new Set(outputs.map(output => output.driver))];
      driver.replaceChildren(...drivers.map(name => new Option(name, name)));
      if (drivers.includes(state.driver)) driver.value = state.driver;
      showDevices(state.device);
      audioStatus.textContent = outputs.length ? '' : 'Nenhuma saída de áudio disponível.';
      driver.disabled = device.disabled = !outputs.length;
    } catch (error) {
      audioStatus.textContent = message(error);
    }
  });
  driver.addEventListener('change', () => showDevices());
  const closeAudio = find('closeAudio');
  closeAudio.addEventListener('click', () => audioDialog.close());
  audioDialog.addEventListener('cancel', event => { if (applyingAudio) event.preventDefault(); });
  applyAudio.addEventListener('click', async () => {
    applyingAudio = true;
    driver.disabled = device.disabled = applyAudio.disabled = closeAudio.disabled = true;
    audioStatus.textContent = 'Ativando a saída…';
    try {
      const name = await window.bronze.request('audio', { driver: driver.value, device: device.value });
      find('audioOutput').title = name;
      audioDialog.close();
    } catch (error) {
      audioStatus.textContent = message(error);
    } finally {
      applyingAudio = false;
      driver.disabled = device.disabled = applyAudio.disabled = closeAudio.disabled = false;
    }
  });

  const midiDialog = find('midiDialog');
  const midiDevice = find('midiDevice');
  const midiStatus = find('midiStatus');
  const midiButton = find('midiInput');
  const applyMidi = find('applyMidi');
  const closeMidi = find('closeMidi');
  let applyingMidi = false;

  midiButton.addEventListener('click', async () => {
    midiDialog.showModal();
    midiDevice.disabled = applyMidi.disabled = true;
    midiStatus.textContent = 'Buscando controladores MIDI…';
    try {
      const state = await window.bronze.request('midi');
      midiDevice.replaceChildren(new Option('Desativado', ''),
        ...state.inputs.map(input => new Option(input.name, input.id)));
      if (state.inputs.some(input => input.id === state.id)) midiDevice.value = state.id;
      midiStatus.textContent = state.inputs.length ? '' : 'Nenhum controlador MIDI detectado.';
      midiDevice.disabled = applyMidi.disabled = !state.inputs.length && !state.id;
    } catch (error) {
      midiStatus.textContent = message(error);
    }
  });
  closeMidi.addEventListener('click', () => midiDialog.close());
  midiDialog.addEventListener('cancel', event => { if (applyingMidi) event.preventDefault(); });
  applyMidi.addEventListener('click', async () => {
    applyingMidi = true;
    midiDevice.disabled = applyMidi.disabled = closeMidi.disabled = true;
    midiStatus.textContent = '';
    try {
      const state = await window.bronze.request('midi', { id: midiDevice.value });
      midiButton.title = state.inputs.find(input => input.id === state.id)?.name ?? 'Entrada MIDI desativada';
      midiButton.classList.toggle('highlight', Boolean(state.id));
      if (state.warning) midiStatus.textContent = state.warning;
      else midiDialog.close();
    } catch (error) {
      midiStatus.textContent = message(error);
    } finally {
      applyingMidi = false;
      midiDevice.disabled = applyMidi.disabled = closeMidi.disabled = false;
    }
  });

  refresh();
  setInterval(refresh, 75);
})();
