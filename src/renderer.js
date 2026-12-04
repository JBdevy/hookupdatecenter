const $ = (selector) => document.querySelector(selector);
const $$ = (selector) => document.querySelectorAll(selector);
const HOOK_CENTER_IS_MACOS = window.hookUpdateCenter?.platform === 'darwin';

// Pause visual work while the updater is behind the DAW or hidden in the tray.
// Network/bridge, downloads and playback have independent lifetimes.
function updateInterfaceActivity() {
  document.body.classList.toggle('ui-inactive', document.hidden || !document.hasFocus());
}
window.addEventListener('focus', updateInterfaceActivity);
window.addEventListener('blur', updateInterfaceActivity);
document.addEventListener('visibilitychange', updateInterfaceActivity);
updateInterfaceActivity();

let state = null;
let currentYoutubeWatchUrl = "";
let pendingModalRequest = null;
let modalLocked = false;
let hookRenameFolder = null;
let hookRenameLastPreview = null;
let hookRenameMode = 'add';
let hookRenameBusy = false;
let hookRenameSuggestionsKey = '';
let hookRenameSuggestionResizeObserver = null;
let hookRenameSuggestionCandidates = [];
let hookRenameSuggestionUnreadable = 0;
let createProjectDestination = null;
let createProjectFolders = null;
let createProjectAudit = null;
let createProjectBusy = false;
let addProjectFile = null;
let addProjectFolders = null;
let addProjectAudit = null;
let addProjectBusy = false;
let selectedToolsPanel = 'rename';
let hookMidiState = null;
let hookMidiBusy = false;
let macShowModeState = null;
let macShowModeBusy = false;
let hookMarkerState = null;
let hookMarkerBusy = false;
let hookMarkerRefreshing = false;
let hookMarkerRefreshMessage = '';
let hookMarkerRefreshMessageTimer = 0;
let hookMarkerRuntimeState = { active: false };
let hookMarkerSelectedSongIds = new Set();
let hookMarkerKnownSongIds = new Set();
let hookMarkerSelectionProjectKey = '';
let copyProjectState = null;
let copyProjectSourceFolder = null;
let copyProjectDestinationFolder = null;
let copyProjectSelectedDeviceId = '';
let combinedDownloadInProgress = false;
let testDownloadInProgress = false;
let directedDownloadReady = false;
let combinedDownloadReady = { package: false, vsHook: false, hookCenter: false };
let activeUpdateDownloadSurface = '';
let activePreviousProgress = null;
let updateOperationInProgress = false;
async function runExclusiveUpdateAction(action) {
  if (updateOperationInProgress) return;
  updateOperationInProgress = true;
  try {
    return await action();
  } finally {
    updateOperationInProgress = false;
  }
}
let selectedLyricsConfigSlot = 1;
const selectedLyricsPresets = { 1: 'night', 2: 'night' };
let recadosHubSelectedSlot = 'global';
let recadosHubGlobalDraft = '';
let recadosHubTemplates = ['', '', ''];
let recadosHubEditingTemplate = false;
let recadosHubPinned = false;
let recadosHubNoticeActive = false;
let recadosHubExpiresAt = 0;
let recadosHubRemainingMs = 0;
let recadosHubCountdownTimer = 0;
let updateDescriptionFitFrame = 0;
let updateDescriptionResizeObserver = null;
let currentBridgeState = null;
let chatHookState = null;
let chatHookPollTimer = 0;
let chatHookPollInFlight = false;
let chatHookAccountRevision = 0;
let chatHookSending = false;
let chatHookSelectedMedia = null;
let chatHookVoiceRecorder = null;
let chatHookVoiceTimer = 0;
let chatHookVoiceFinishing = false;
let chatHookLastMessageId = 0;
let chatHookRevision = 0;
let chatHookClearedAt = '';
let chatHookLastPollAt = 0;
let chatAdminPassword = '';
let chatAdminPasswordResolver = null;
let chatHookEditingMessageId = 0;
let chatHookReplyingMessageId = 0;
let chatHookActionMessageId = 0;
let chatHookMessageHoldTimer = 0;
let chatHookMessageHoldStart = null;
let chatHookSuppressClickUntil = 0;
let releaseNotesReadResolver = null;
let releaseNotesReadScrollFrame = 0;
let hookTutorialGroups = { tutorials: [], questions: [] };
let hookTutorialCategory = 'tutorials';
let pingPongResizeObserver = null;
let accountLoginBusy = false;
let accountLoginTransitionActive = false;
let accountWelcomeTimer = 0;
let accountAccessRevision = 0;
let accountLoginCodeChallengeId = '';
let accountLoginCodeEmail = '';
const chatHookMessagesById = new Map();

function loginDocumentDigits(value) {
  return String(value || '').replace(/\D/g, '').slice(0, 14);
}

function formatLoginDocument(value) {
  const digits = loginDocumentDigits(value);
  if (digits.length > 11) {
    return digits
      .replace(/^(\d{2})(\d)/, '$1.$2')
      .replace(/^(\d{2})\.(\d{3})(\d)/, '$1.$2.$3')
      .replace(/^(\d{2})\.(\d{3})\.(\d{3})(\d)/, '$1.$2.$3/$4')
      .replace(/(\d{4})(\d{1,2})$/, '$1-$2');
  }
  return digits
    .replace(/^(\d{3})(\d)/, '$1.$2')
    .replace(/^(\d{3})\.(\d{3})(\d)/, '$1.$2.$3')
    .replace(/(\d{3})(\d{1,2})$/, '$1-$2');
}

function setupLoginDocumentInput(input) {
  if (!input) return;
  input.addEventListener('input', () => {
    input.value = formatLoginDocument(input.value);
  });
}

function isAccountLoggedIn(nextState = state) {
  return nextState?.deviceLoggedIn === true;
}

function accountWelcomeName(value) {
  return String(value || '').trim();
}

function setAccountLoginBusy(busy) {
  accountLoginBusy = busy;
  const gateButton = $('#accountLoginButton');
  const codeEntryButton = $('#accountLoginCodeButton');
  const codeConfirmButton = $('#accountLoginCodeConfirmButton');
  const codeResendButton = $('#accountLoginCodeResendButton');
  const codeBackButton = $('#accountLoginCodeBackButton');
  if (gateButton) {
    gateButton.disabled = busy;
    gateButton.textContent = busy ? 'Entrando...' : 'Entrar';
  }
  if (codeEntryButton) codeEntryButton.disabled = busy;
  if (codeConfirmButton) {
    codeConfirmButton.disabled = busy;
    codeConfirmButton.textContent = busy ? 'Confirmando...' : 'Confirmar código';
  }
  if (codeResendButton) codeResendButton.disabled = busy;
  if (codeBackButton) codeBackButton.disabled = busy;
}

function setAccountLoginCodeMode(active, details = {}) {
  const documentFields = $('#accountDocumentLoginFields');
  const codeStep = $('#accountLoginCodeStep');
  const emailInput = $('#accountLoginEmail');
  const codeInput = $('#accountLoginCode');
  const codeHint = $('#accountLoginCodeHint');
  documentFields?.classList.toggle('hidden', active);
  codeStep?.classList.toggle('hidden', !active);
  codeStep?.setAttribute('aria-hidden', String(!active));
  if (emailInput) emailInput.readOnly = active;
  if (!active) {
    accountLoginCodeChallengeId = '';
    accountLoginCodeEmail = '';
    if (codeInput) codeInput.value = '';
    return;
  }
  if (details.challengeId) {
    const nextChallengeId = String(details.challengeId);
    if (nextChallengeId !== accountLoginCodeChallengeId && codeInput) codeInput.value = '';
    accountLoginCodeChallengeId = nextChallengeId;
  }
  if (details.email) accountLoginCodeEmail = String(details.email).trim();
  if (codeHint) codeHint.textContent = details.message || 'Digite o código de 6 dígitos enviado ao seu e-mail.';
  setTimeout(() => codeInput?.focus(), 50);
}

function emailVerificationPayload(response) {
  const candidate = response?.result?.verificationRequired === true ? response.result : response;
  return candidate?.verificationRequired === true ? candidate : null;
}

function promptLicenseEmailCode({ title, verification, errorMessage = '', resendAt = 0, retryAt = 0 }) {
  return new Promise((resolve) => {
    const backdrop = $('#licenseEmailCodeModal');
    const input = $('#licenseEmailCodeInput');
    const confirmButton = $('#licenseEmailCodeConfirm');
    const cancelButton = $('#licenseEmailCodeCancel');
    const resendButton = $('#licenseEmailCodeResend');
    const error = $('#licenseEmailCodeError');
    if (!backdrop || !input || !confirmButton || !cancelButton || !resendButton || !error) {
      resolve({ action:'cancel' });
      return;
    }

    $('#licenseEmailCodeTitle').textContent = title || 'Digite o código';
    $('#licenseEmailCodeMessage').textContent = verification?.ok === false
      ? 'Digite o código de 6 dígitos enviado para o e-mail da compra.'
      : (verification?.message || 'Enviamos um código de 6 dígitos para o e-mail da compra.');
    $('#licenseEmailCodeAddress').textContent = verification?.maskedEmail || '';
    error.textContent = errorMessage || '';
    input.value = '';
    backdrop.classList.remove('hidden');

    let countdownTimer = 0;
    let retryFinished = false;
    const hadRetryCooldown = retryAt > Date.now();
    const updateCountdowns = () => {
      const resendSeconds = Math.max(0, Math.ceil((resendAt - Date.now()) / 1000));
      const retrySeconds = Math.max(0, Math.ceil((retryAt - Date.now()) / 1000));
      resendButton.disabled = resendSeconds > 0;
      resendButton.textContent = resendSeconds > 0 ? `Reenviar (${resendSeconds}s)` : 'Reenviar';
      input.disabled = retrySeconds > 0;
      confirmButton.disabled = retrySeconds > 0;
      confirmButton.textContent = retrySeconds > 0 ? `Aguarde (${retrySeconds}s)` : 'Confirmar';
      if (retrySeconds > 0) {
        error.textContent = `Muitas tentativas. Aguarde ${retrySeconds}s para tentar novamente.`;
      } else if (hadRetryCooldown && !retryFinished) {
        retryFinished = true;
        error.textContent = 'Você já pode tentar novamente.';
        setTimeout(() => input.focus(), 40);
      }
      if (!resendSeconds && !retrySeconds && countdownTimer) {
        clearInterval(countdownTimer);
        countdownTimer = 0;
      }
    };
    updateCountdowns();
    if (resendAt > Date.now() || retryAt > Date.now()) countdownTimer = setInterval(updateCountdowns, 250);

    const finish = (value) => {
      if (countdownTimer) clearInterval(countdownTimer);
      backdrop.classList.add('hidden');
      input.oninput = null;
      input.onkeydown = null;
      confirmButton.onclick = null;
      cancelButton.onclick = null;
      resendButton.onclick = null;
      resolve(value);
    };
    const confirm = () => {
      if (retryAt > Date.now()) return;
      const code = String(input.value || '').replace(/\D/g, '').slice(0, 6);
      if (code.length !== 6) {
        error.textContent = 'Digite os 6 números enviados por e-mail.';
        input.focus();
        return;
      }
      finish({ action:'confirm', code });
    };
    input.oninput = () => {
      input.value = String(input.value || '').replace(/\D/g, '').slice(0, 6);
      error.textContent = '';
    };
    input.onkeydown = (event) => {
      if (event.key === 'Enter') confirm();
      if (event.key === 'Escape') finish({ action:'cancel' });
    };
    confirmButton.onclick = confirm;
    cancelButton.onclick = () => finish({ action:'cancel' });
    resendButton.onclick = () => {
      if (!resendButton.disabled) finish({ action:'resend' });
    };
    if (!input.disabled) setTimeout(() => input.focus(), 40);
  });
}

async function runEmailVerifiedLicenseAction(operation, title) {
  let response = await operation({});
  let verification = emailVerificationPayload(response);
  let resendAt = verification
    ? Date.now() + Math.max(0, Number(verification.resendAfterSeconds ?? 60)) * 1000
    : 0;
  let retryAt = verification?.reason === 'code_cooldown'
    ? Date.now() + Math.max(1, Number(verification.retryAfterSeconds) || 60) * 1000
    : 0;
  let errorMessage = verification?.ok === false ? verification.message || '' : '';

  while (verification) {
    const answer = await promptLicenseEmailCode({ title, verification, errorMessage, resendAt, retryAt });
    if (answer.action === 'cancel') return null;
    if (answer.action === 'resend') {
      try {
        response = await operation({});
        verification = emailVerificationPayload(response);
        resendAt = verification
          ? Date.now() + Math.max(0, Number(verification.resendAfterSeconds ?? 60)) * 1000
          : 0;
        retryAt = verification?.reason === 'code_cooldown'
          ? Date.now() + Math.max(1, Number(verification.retryAfterSeconds) || 60) * 1000
          : 0;
        errorMessage = verification?.ok === false ? verification.message || '' : '';
      } catch (error) {
        errorMessage = cleanErrorMessage(error);
      }
      continue;
    }
    try {
      response = await operation({
        challengeId:verification.challengeId,
        verificationCode:answer.code
      });
      verification = emailVerificationPayload(response);
      retryAt = verification?.reason === 'code_cooldown'
        ? Date.now() + Math.max(1, Number(verification.retryAfterSeconds) || 60) * 1000
        : 0;
      errorMessage = verification?.ok === false ? verification.message || 'Código inválido.' : '';
    } catch (error) {
      errorMessage = cleanErrorMessage(error);
      const retryMatch = errorMessage.match(/aguarde\s+(\d+)s/i);
      retryAt = retryMatch ? Date.now() + Math.max(1, Number(retryMatch[1]) || 60) * 1000 : 0;
    }
  }
  return response;
}

function syncAccountAccessState(nextState = state) {
  const gate = $('#accountLoginGate');
  const welcome = $('#accountWelcomeScreen');
  const loggedIn = isAccountLoggedIn(nextState);
  document.body.classList.remove('auth-pending');

  if (accountLoginTransitionActive) return;

  document.body.classList.toggle('account-locked', !loggedIn);
  gate?.classList.toggle('hidden', loggedIn);
  gate?.setAttribute('aria-hidden', String(loggedIn));
  if (!loggedIn) {
    welcome?.classList.add('hidden');
    welcome?.classList.remove('is-showing');
    welcome?.setAttribute('aria-hidden', 'true');
    const input = $('#accountLoginEmail');
    if (input && !input.value) input.value = nextState?.deviceLoginEmail || '';
    setTimeout(() => input?.focus(), 80);
  }
}

function showAccountWelcome(name, email) {
  const gate = $('#accountLoginGate');
  const welcome = $('#accountWelcomeScreen');
  const welcomeGreeting = $('#accountWelcomeGreeting');
  const welcomeName = $('#accountWelcomeName');
  if (!welcome) return Promise.resolve();

  if (accountWelcomeTimer) clearTimeout(accountWelcomeTimer);
  const customerName = accountWelcomeName(name);
  if (welcomeGreeting) welcomeGreeting.textContent = customerName ? 'Bem-vindo,' : 'Bem-vindo';
  if (welcomeName) {
    welcomeName.textContent = customerName;
    welcomeName.classList.toggle('hidden', !customerName);
  }
  document.body.classList.add('account-locked');
  gate?.classList.add('hidden');
  gate?.setAttribute('aria-hidden', 'true');
  welcome.classList.remove('hidden');
  welcome.setAttribute('aria-hidden', 'false');
  // Reinicia a animacao mesmo quando o usuario troca de conta sem fechar o app.
  welcome.classList.remove('is-showing');
  void welcome.offsetWidth;
  welcome.classList.add('is-showing');

  return new Promise((resolve) => {
    accountWelcomeTimer = setTimeout(() => {
      accountWelcomeTimer = 0;
      welcome.classList.remove('is-showing');
      welcome.classList.add('hidden');
      welcome.setAttribute('aria-hidden', 'true');
      resolve();
    }, 2000);
  });
}

async function performAccountLogin(email, document) {
  const cleanEmail = String(email || '').trim();
  const cleanDocument = loginDocumentDigits(document);
  if (!cleanEmail || !cleanEmail.includes('@')) {
    throw new Error('Digite o e-mail usado na compra.');
  }
  if (![11, 14].includes(cleanDocument.length)) {
    throw new Error('Digite o CPF ou CNPJ usado na compra.');
  }
  if (accountLoginBusy) return null;

  const revision = ++accountAccessRevision;
  resetChatHookAccountState();
  setAccountLoginBusy(true);
  accountLoginTransitionActive = true;
  try {
    const result = await window.hookUpdateCenter.loginLicenseDevices({ email:cleanEmail, document:cleanDocument });
    const nextState = result.state || await window.hookUpdateCenter.getState();
    if (revision !== accountAccessRevision) return null;
    renderState(nextState);
    await showAccountWelcome(result?.result?.name || nextState?.deviceLoginName, result?.result?.email || cleanEmail);
    if (revision !== accountAccessRevision) return null;
    accountLoginTransitionActive = false;
    syncAccountAccessState(state);
    return result;
  } catch (error) {
    if (revision !== accountAccessRevision) return null;
    accountLoginTransitionActive = false;
    syncAccountAccessState(state);
    throw error;
  } finally {
    setAccountLoginBusy(false);
  }
}

async function performAccountCodeLogin(email, challengeId, code) {
  const cleanEmail = String(email || '').trim();
  const cleanCode = String(code || '').replace(/\D/g, '').slice(0, 6);
  if (!cleanEmail || !cleanEmail.includes('@')) throw new Error('Digite o e-mail usado na compra.');
  if (!challengeId || cleanCode.length !== 6) throw new Error('Digite o código de 6 dígitos enviado por e-mail.');
  if (accountLoginBusy) return null;

  const revision = ++accountAccessRevision;
  resetChatHookAccountState();
  setAccountLoginBusy(true);
  accountLoginTransitionActive = true;
  try {
    const result = await window.hookUpdateCenter.verifyLicenseLoginCode({
      email:cleanEmail,
      challengeId,
      verificationCode:cleanCode
    });
    const nextState = result.state || await window.hookUpdateCenter.getState();
    if (revision !== accountAccessRevision) return null;
    renderState(nextState);
    await showAccountWelcome(result?.result?.name || nextState?.deviceLoginName, result?.result?.email || cleanEmail);
    if (revision !== accountAccessRevision) return null;
    setAccountLoginCodeMode(false);
    accountLoginTransitionActive = false;
    syncAccountAccessState(state);
    return result;
  } catch (error) {
    if (revision !== accountAccessRevision) return null;
    accountLoginTransitionActive = false;
    syncAccountAccessState(state);
    throw error;
  } finally {
    setAccountLoginBusy(false);
  }
}

function setupAccountAccess() {
  setupLoginDocumentInput($('#accountLoginDocument'));
  $('#accountLoginCode')?.addEventListener('input', (event) => {
    event.currentTarget.value = String(event.currentTarget.value || '').replace(/\D/g, '').slice(0, 6);
  });
  $('#accountLoginForm')?.addEventListener('submit', async (event) => {
    event.preventDefault();
    if (accountLoginCodeChallengeId) {
      $('#accountLoginCodeConfirmButton')?.click();
      return;
    }
    const message = $('#accountLoginMessage');
    const input = $('#accountLoginEmail');
    if (message) message.textContent = '';
    try {
      const result = await performAccountLogin(input?.value || '', $('#accountLoginDocument')?.value || '');
      if (!result) return;
      if (result?.result?.reason === 'device_limit') {
        setView('devices');
        showModal({ title: 'Remova 1 dispositivo', message: result.result.message || 'Remova 1 dispositivo primeiro.', type: 'error' });
      }
    } catch (error) {
      if (message) message.textContent = friendlyError(error, 'Não foi possível entrar. Tente novamente.');
      input?.focus();
    }
  });

  const requestCode = async () => {
    if (accountLoginBusy) return;
    const message = $('#accountLoginMessage');
    const emailInput = $('#accountLoginEmail');
    const email = String(emailInput?.value || accountLoginCodeEmail || '').trim();
    if (!email || !email.includes('@')) {
      if (message) message.textContent = 'Digite o e-mail usado na compra.';
      emailInput?.focus();
      return;
    }
    if (message) message.textContent = 'Enviando código...';
    setAccountLoginBusy(true);
    try {
      const result = await window.hookUpdateCenter.requestLicenseLoginCode({ email });
      setAccountLoginCodeMode(true, {
        challengeId:result.challengeId,
        email,
        message:result.message || `Enviamos um código para ${result.maskedEmail || 'seu e-mail'}.`
      });
      if (message) message.textContent = '';
    } catch (error) {
      if (message) message.textContent = friendlyError(error, 'Não foi possível enviar o código. Tente novamente.');
      if (!accountLoginCodeChallengeId) emailInput?.focus();
    } finally {
      setAccountLoginBusy(false);
    }
  };

  $('#accountLoginCodeButton')?.addEventListener('click', requestCode);
  $('#accountLoginCodeResendButton')?.addEventListener('click', requestCode);
  $('#accountLoginCodeBackButton')?.addEventListener('click', () => {
    if (accountLoginBusy) return;
    setAccountLoginCodeMode(false);
    if ($('#accountLoginMessage')) $('#accountLoginMessage').textContent = '';
    setTimeout(() => $('#accountLoginDocument')?.focus(), 30);
  });
  $('#accountLoginCodeConfirmButton')?.addEventListener('click', async () => {
    const message = $('#accountLoginMessage');
    if (message) message.textContent = '';
    try {
      const result = await performAccountCodeLogin(
        accountLoginCodeEmail || $('#accountLoginEmail')?.value || '',
        accountLoginCodeChallengeId,
        $('#accountLoginCode')?.value || ''
      );
      if (!result) return;
      if (result?.result?.reason === 'device_limit') {
        setView('devices');
        showModal({ title:'Remova 1 dispositivo', message:result.result.message || 'Remova 1 dispositivo primeiro.', type:'error' });
      }
    } catch (error) {
      if (message) message.textContent = friendlyError(error, 'Não foi possível confirmar o código.');
      $('#accountLoginCode')?.focus();
    }
  });

  $('#devicesLogoutButton')?.addEventListener('click', async () => {
    accountAccessRevision += 1;
    accountLoginTransitionActive = false;
    resetChatHookAccountState();
    const button = $('#devicesLogoutButton');
    try {
      if (button) {
        button.disabled = true;
        button.textContent = 'Saindo...';
      }
      const result = await window.hookUpdateCenter.logoutLicenseDevices();
      const loginInput = $('#accountLoginEmail');
      if (loginInput) loginInput.value = '';
      if ($('#accountLoginDocument')) $('#accountLoginDocument').value = '';
      setAccountLoginCodeMode(false);
      if ($('#accountLoginMessage')) $('#accountLoginMessage').textContent = '';
      setView('home');
      renderState(result.state || await window.hookUpdateCenter.getState());
    } catch (error) {
      showModal({ title: 'Dispositivos', message: friendlyError(error, 'Não foi possível sair. Tente novamente.'), type: 'error' });
    } finally {
      if (button) {
        button.disabled = false;
        button.textContent = 'Sair';
      }
    }
  });
}
function setLyricsConfigSlot(slot) {
  selectedLyricsConfigSlot = Number(slot) === 2 ? 2 : 1;

  $$('[data-lyrics-config-slot]').forEach((button) => {
    const active = Number(button.dataset.lyricsConfigSlot) === selectedLyricsConfigSlot;
    button.classList.toggle('active', active);
    button.setAttribute('aria-selected', String(active));
  });

  $$('[data-lyrics-config-panel]').forEach((panel) => {
    const active = Number(panel.dataset.lyricsConfigPanel) === selectedLyricsConfigSlot;
    panel.classList.toggle('active', active);
  });
}

async function applyLyricsPreset(slot, preset) {
  const id = Number(slot) === 2 ? 2 : 1;
  const isDay = preset === 'day';
  selectedLyricsPresets[id] = isDay ? 'day' : 'night';
  const colors = isDay
    ? { text: '#ffffff', highlight: '#d97706', textBox: '#ffffff', clock: '#ffffff', border: '#ffffff', song: '#ffffff', queue: '#ffffff', progress: '#ffffff' }
    : { text: '#ffea00', highlight: '#00ff55', textBox: '#ffea00', clock: '#00ff55', border: '#00ff55', song: '#00ff55', queue: '#ffea00', progress: '#ffea00' };
  const fieldMap = {
    text: `#lyricsTextColor${id}`,
    highlight: `#lyricsHighlightColor${id}`,
    textBox: `#lyricsTextBoxColor${id}`,
    clock: `#lyricsClockColor${id}`,
    border: `#lyricsBorderColor${id}`,
    song: `#lyricsSongNameColor${id}`,
    queue: `#lyricsQueueNameColor${id}`,
    progress: `#lyricsProgressColor${id}`
  };
  Object.entries(fieldMap).forEach(([key, selector]) => {
    const input = $(selector);
    if (input) input.value = colors[key];
  });
  await saveLyricsSettingsFromForm(id);
  $$(`[data-lyrics-preset-slot="${id}"]`).forEach((button) => {
    button.classList.toggle('preset-selected', button.dataset.lyricsPreset === selectedLyricsPresets[id]);
  });
}

function openTechnicalNoticeModal() {
  $('#technicalNoticeModal')?.classList.remove('hidden');
  $('#closeTechnicalNoticeModalButton')?.focus();
}

function closeTechnicalNoticeModal() {
  $('#technicalNoticeModal')?.classList.add('hidden');
}

async function openRecadosModal() {
  try { applyTechnicalNoticeSettingsToForm(await window.hookUpdateCenter.getTechnicalNoticeSettings()); } catch (_) {}
  syncHubRecadosModal();
  ensureHubRecadosCountdown();
  if (recadosHubNoticeActive) updateHubRecadosCountdown();
  else $('#recadosModalStatus').textContent = '';
  $('#recadosModal')?.classList.remove('hidden');
  $('#recadosDraftInput')?.focus();
}

function closeRecadosModal() {
  const input = $('#recadosDraftInput');
  if (input) {
    if (recadosHubSelectedSlot === 'global') recadosHubGlobalDraft = input.value;
    else if (recadosHubEditingTemplate) recadosHubTemplates[Number(recadosHubSelectedSlot)] = input.value;
  }
  $('#recadosModal')?.classList.add('hidden');
}

async function exitRecadosModal() {
  try {
    await window.hookUpdateCenter.cancelRecadosNotice();
    recadosHubNoticeActive = false;
    recadosHubExpiresAt = 0;
    recadosHubRemainingMs = 0;
    recadosHubPinned = false;
  } catch (_) {}
  closeRecadosModal();
}

function updateHubRecadosCountdown() {
  if (!recadosHubNoticeActive) return;
  const remainingMs = recadosHubPinned
    ? Math.max(0, Number(recadosHubRemainingMs || 0))
    : Math.max(0, Number(recadosHubExpiresAt || 0) - Date.now());
  const status = $('#recadosModalStatus');
  if (!status) return;
  if (remainingMs <= 0) {
    recadosHubNoticeActive = false;
    status.textContent = 'RECADO EXPIRADO';
    return;
  }
  status.textContent = `RECADO ATIVO: ${Math.ceil(remainingMs / 1000)}s`;
}

function ensureHubRecadosCountdown() {
  if (!recadosHubCountdownTimer) recadosHubCountdownTimer = window.setInterval(updateHubRecadosCountdown, 250);
}

function syncHubRecadosModal() {
  const input = $('#recadosDraftInput');
  const selectedIsGlobal = recadosHubSelectedSlot === 'global';
  const selectedIndex = selectedIsGlobal ? -1 : Number(recadosHubSelectedSlot);
  if (input) {
    const value = selectedIsGlobal ? recadosHubGlobalDraft : (recadosHubTemplates[selectedIndex] || '');
    if (document.activeElement !== input || input.value !== value) input.value = value;
    input.readOnly = !selectedIsGlobal && !recadosHubEditingTemplate;
    input.placeholder = selectedIsGlobal ? 'Digite o recado técnico...' : `Conteúdo do Recado ${selectedIndex + 1}`;
  }
  $$('[data-recados-slot]').forEach((button) => button.classList.toggle('active', button.dataset.recadosSlot === String(recadosHubSelectedSlot)));
  const edit = $('#editRecadosTemplateButton');
  if (edit) {
    edit.classList.toggle('hidden', selectedIsGlobal);
    edit.classList.toggle('saving', recadosHubEditingTemplate);
    edit.textContent = recadosHubEditingTemplate ? 'SALVAR' : 'EDITAR';
  }
  const pin = $('#toggleRecadosPinButton');
  if (pin) {
    pin.classList.toggle('active', recadosHubPinned);
    pin.setAttribute('aria-pressed', recadosHubPinned ? 'true' : 'false');
    pin.textContent = recadosHubPinned ? 'FIXADO' : 'FIXAR';
  }
}

function selectHubRecadosSlot(slot) {
  const input = $('#recadosDraftInput');
  if (input) {
    if (recadosHubSelectedSlot === 'global') recadosHubGlobalDraft = input.value;
    else if (recadosHubEditingTemplate) recadosHubTemplates[Number(recadosHubSelectedSlot)] = input.value;
  }
  recadosHubSelectedSlot = slot === 'global' ? 'global' : Math.max(0, Math.min(2, Number(slot)));
  recadosHubEditingTemplate = false;
  $('#recadosModalStatus').textContent = '';
  syncHubRecadosModal();
}

async function toggleHubRecadosTemplateEdit() {
  if (recadosHubSelectedSlot === 'global') return;
  const input = $('#recadosDraftInput');
  if (!recadosHubEditingTemplate) {
    recadosHubEditingTemplate = true;
    syncHubRecadosModal();
    input?.focus();
    return;
  }
  recadosHubTemplates[Number(recadosHubSelectedSlot)] = String(input?.value || '').trim();
  try {
    await saveTechnicalNoticeSettingsFromForm();
    recadosHubEditingTemplate = false;
    $('#recadosModalStatus').textContent = 'RECADO SALVO';
  } catch (error) {
    $('#recadosModalStatus').textContent = friendlyError(error, 'Não foi possível salvar o recado.');
  }
  syncHubRecadosModal();
}

function cleanErrorMessage(error) {
  let message = String(error?.message || error || 'Erro inesperado.');
  message = message.replace(/^Error invoking remote method '[^']+':\s*/i, '');
  message = message.replace(/^Error:\s*/i, '');
  return message.trim() || 'Erro inesperado.';
}

function friendlyError(error, fallback) {
  const message = cleanErrorMessage(error);
  const lower = message.toLowerCase();

  const userFacingUpdateErrors = [
    'feche as configurações do tp',
    'feche as configuracoes do tp',
    'o aplicativo de configurações do tp',
    'o aplicativo de configuracoes do tp',
    'a cópia das configurações do tp',
    'a copia das configuracoes do tp',
    'o instalador da atualização da hook center não foi encontrado',
    'o instalador da atualizacao da hook center nao foi encontrado',
    'o instalador local da hook center não foi encontrado',
    'o instalador local da hook center nao foi encontrado',
    'não foi possível abrir o instalador da hook center',
    'nao foi possivel abrir o instalador da hook center',
    'não foi possível preparar o instalador da hook center',
    'nao foi possivel preparar o instalador da hook center',
    'chat hook',
    'mensagens permitidas hoje',
    'aguarde ',
    'somente administradores do chat',
    'código incorreto',
    'codigo incorreto',
    'código inválido',
    'codigo invalido',
    'código expirou',
    'codigo expirou',
    'código bloqueado',
    'codigo bloqueado',
    'digite o código de 6 dígitos',
    'digite o codigo de 6 digitos',
    'não encontramos uma compra para este e-mail',
    'nao encontramos uma compra para este e-mail',
    'o envio do código',
    'o envio do codigo',
    'não foi possível enviar o código',
    'nao foi possivel enviar o codigo',
    'muitos códigos',
    'muitos codigos',
    'não pertence a este computador',
    'nao pertence a este computador',
    'escolha uma imagem',
    'a imagem deve ter no máximo',
    'a imagem deve ter no maximo',
    'vídeos não são permitidos',
    'videos nao sao permitidos',
    'digite uma mensagem ou escolha uma imagem'
  ];
  if (userFacingUpdateErrors.some((item) => lower.includes(item))) {
    return message;
  }

  const technicalPatterns = [
    'osascript',
    'administrator privileges',
    'with administrator',
    'eacces',
    'eperm',
    'permission denied',
    'operation not permitted',
    'command failed',
    'execfilesync',
    'child_process',
    'sys_runtime',
    'vscore',
    'hookdeveloper',
    'application support',
    'programdata',
    '.dat',
    'base64 -d',
    'base64 -D',
    'cancelled',
    'canceled',
    'cancelado',
    'user canceled',
    'user cancelled',
    '-128'
  ];

  if (technicalPatterns.some((item) => lower.includes(item))) {
    return fallback || 'Não foi possível concluir a operação. Tente novamente.';
  }

  if (lower.includes('cpf não encontrado') || lower.includes('cpf nao encontrado')) {
    return 'Não encontramos uma compra ativa para os dados informados.\nVerifique o CPF/CNPJ e o e-mail usados na compra.';
  }

  if (lower.includes('e-mail') || lower.includes('email')) {
    if (lower.includes('não encontrado') || lower.includes('nao encontrado') || lower.includes('não confere') || lower.includes('nao confere')) {
      return 'Não encontramos uma compra ativa para os dados informados.\nVerifique o CPF/CNPJ e o e-mail usados na compra.';
    }
  }

  if (lower.includes('compra ativa') || lower.includes('dados informados')) {
    return 'Não encontramos uma compra ativa para os dados informados.\nVerifique o CPF/CNPJ e o e-mail usados na compra.';
  }

  if (lower.includes('cancelamento da assinatura') || lower.includes('assinatura está atrasada') || lower.includes('assinatura esta atrasada') || lower.includes('licença será removido') || lower.includes('licenca sera removido') || lower.includes('terceiros') || lower.includes('compartilhamento')) {
    return message;
  }

  if (lower.includes('já possui') || lower.includes('ja possui') || lower.includes('limite') || lower.includes('computadores') || lower.includes('remova 1 dispositivo')) {
    return message;
  }

  if (lower.includes('network') || lower.includes('fetch failed') || lower.includes('failed to fetch')) {
    return 'Não foi possível verificar agora.\nVerifique sua internet e tente novamente.';
  }

  return fallback || 'Não foi possível concluir a operação. Tente novamente.';
}

function resetModalControls() {
  const backdrop = $('#appModal');
  const okButton = $('#modalOkButton');
  const alternativeButton = $('#modalAlternativeButton');
  const cancelButton = $('#modalCancelButton');
  backdrop?.classList.remove('reinstall-source-choice', 'modal-blocking');
  modalLocked = false;
  if (okButton) {
    okButton.textContent = 'OK';
    okButton.disabled = false;
    okButton.classList.remove('hidden');
  }
  if (alternativeButton) {
    alternativeButton.textContent = 'Reinstalar do PC';
    alternativeButton.disabled = false;
    alternativeButton.title = '';
    alternativeButton.classList.add('hidden');
  }
  if (cancelButton) {
    cancelButton.textContent = 'Cancelar';
    cancelButton.disabled = false;
    cancelButton.classList.add('hidden');
  }
}

function showModal({ title = 'Aviso', message = '', type = 'info' }) {
  const backdrop = $('#appModal');
  const icon = $('#modalIcon');
  resetModalControls();
  $('#modalTitle').textContent = title;
  $('#modalMessage').textContent = message;
  icon.className = `modal-icon ${type}`;
  icon.textContent = type === 'success' ? '✓' : (type === 'error' ? '×' : 'i');
  backdrop.classList.remove('hidden');
  $('#modalOkButton').focus();
}

function showBlockingModal({
  title = 'Aguarde',
  message = 'A operação está sendo concluída.'
} = {}) {
  showModal({ title, message, type: 'loading' });
  modalLocked = true;
  $('#appModal')?.classList.add('modal-blocking');
  $('#modalOkButton')?.classList.add('hidden');
}

function closeBlockingModal() {
  if (!modalLocked) return;
  modalLocked = false;
  settleModal(false);
}

function settleModal(value) {
  const request = pendingModalRequest;
  pendingModalRequest = null;
  $('#appModal').classList.add('hidden');
  resetModalControls();
  if (request) request.resolve(value);
}

function hideModal() {
  if (modalLocked) return;
  const dismissValue = pendingModalRequest
    ? pendingModalRequest.dismissValue
    : false;
  settleModal(dismissValue);
}

function confirmModal({ title = 'Confirmar', message = '', type = 'info', okText = 'Continuar', cancelText = 'Cancelar' }) {
  return new Promise((resolve) => {
    pendingModalRequest = {
      resolve,
      okValue: true,
      alternativeValue: null,
      cancelValue: false,
      dismissValue: false
    };
    showModal({ title, message, type });
    const okButton = $('#modalOkButton');
    const cancelButton = $('#modalCancelButton');
    okButton.textContent = okText;
    cancelButton.textContent = cancelText;
    cancelButton.classList.remove('hidden');
  });
}

function noticeModal({ title = 'Aviso', message = '', type = 'info', okText = 'OK' }) {
  return new Promise((resolve) => {
    pendingModalRequest = {
      resolve,
      okValue: true,
      alternativeValue: null,
      cancelValue: false,
      dismissValue: false
    };
    showModal({ title, message, type });
    const okButton = $('#modalOkButton');
    const cancelButton = $('#modalCancelButton');
    okButton.textContent = okText;
    if (cancelButton) cancelButton.classList.add('hidden');
  });
}

function reinstallSourceModal({ title = 'Reinstalar esta versão?', computerAvailable = false } = {}) {
  return new Promise((resolve) => {
    pendingModalRequest = {
      resolve,
      okValue: 'internet',
      alternativeValue: 'computer',
      cancelValue: null,
      dismissValue: null
    };
    showModal({
      title,
      message: computerAvailable
        ? 'Escolha se deseja baixar os arquivos novamente ou usar a cópia salva neste computador.'
        : 'Esta versão não está salva neste computador. Para reinstalar, baixe os arquivos novamente pela internet.',
      type: 'info'
    });
    const backdrop = $('#appModal');
    const okButton = $('#modalOkButton');
    const alternativeButton = $('#modalAlternativeButton');
    const cancelButton = $('#modalCancelButton');
    backdrop?.classList.add('reinstall-source-choice');
    if (okButton) okButton.textContent = 'Baixar da internet';
    if (alternativeButton) {
      alternativeButton.textContent = 'Reinstalar do PC';
      alternativeButton.disabled = !computerAvailable;
      alternativeButton.title = computerAvailable ? '' : 'Esta versão não está salva neste computador.';
      alternativeButton.classList.remove('hidden');
    }
    if (cancelButton) {
      cancelButton.textContent = 'Cancelar';
      cancelButton.classList.remove('hidden');
    }
    okButton?.focus();
  });
}

function stopReleaseNotesScrollHint() {
  if (releaseNotesReadScrollFrame) {
    cancelAnimationFrame(releaseNotesReadScrollFrame);
    releaseNotesReadScrollFrame = 0;
  }
}

function closeReleaseNotesReadModal(accepted = false) {
  stopReleaseNotesScrollHint();
  const modal = $('#releaseNotesReadModal');
  const content = $('#releaseNotesReadContent');
  modal?.classList.add('hidden');
  if (content) content.scrollTop = 0;
  const resolve = releaseNotesReadResolver;
  releaseNotesReadResolver = null;
  if (resolve) resolve(Boolean(accepted));
}

function startReleaseNotesScrollHint() {
  const content = $('#releaseNotesReadContent');
  if (!content) return;
  stopReleaseNotesScrollHint();
  content.scrollTop = 0;
  const maxScroll = content.scrollHeight - content.clientHeight;
  if (maxScroll <= 4) return;

  const peak = Math.min(maxScroll, Math.max(56, content.clientHeight * 0.16));
  const duration = 1000;
  const startedAt = performance.now();
  const step = (now) => {
    const progress = Math.min(1, (now - startedAt) / duration);
    content.scrollTop = peak * Math.sin(Math.PI * progress);
    if (progress < 1) {
      releaseNotesReadScrollFrame = requestAnimationFrame(step);
    } else {
      releaseNotesReadScrollFrame = 0;
      content.scrollTop = 0;
    }
  };
  releaseNotesReadScrollFrame = requestAnimationFrame(step);
}

function showReleaseNotesReadModal(message) {
  if (releaseNotesReadResolver) closeReleaseNotesReadModal(false);
  const modal = $('#releaseNotesReadModal');
  const content = $('#releaseNotesReadContent');
  if (!modal || !content) return Promise.resolve(false);

  content.textContent = String(message || 'Nenhuma Release Note foi publicada para esta versão.');
  content.scrollTop = 0;
  modal.classList.remove('hidden');

  return new Promise((resolve) => {
    releaseNotesReadResolver = resolve;
    requestAnimationFrame(() => {
      requestAnimationFrame(startReleaseNotesScrollHint);
    });
    $('#releaseNotesReadContinue')?.focus();
  });
}

async function showDownloadDescriptionNotice(updateOverride = null) {
  const releaseNotes = String(
    updateOverride?.releaseNotes ||
    state?.latestUpdate?.releaseNotes ||
    state?.hookCenterLatest?.releaseNotes ||
    updateOverride?.description ||
    state?.latestUpdate?.description ||
    state?.hookCenterLatest?.notes ||
    'Nenhuma Release Note foi publicada para esta versão.'
  ).trim();
  return showReleaseNotesReadModal(releaseNotes);
}

async function ensureLicenseActiveForDownload() {
  if (state?.license?.active === true) return true;

  const shouldActivate = await confirmModal({
    title: 'Ativação necessária',
    message: 'Faça sua ativação primeiro para baixar as atualizações do VS Hook.',
    type: 'info',
    okText: 'Fazer ativação',
    cancelText: 'Cancelar'
  });

  if (shouldActivate) {
    setView('license');
    $('#deviceNameInlineInput')?.focus();
  }

  return false;
}

async function openUpdateVideoExternally() {
  if (!currentYoutubeWatchUrl) {
    showModal({
      title: 'Vídeo indisponível',
      message: 'Nenhum vídeo foi publicado para esta atualização.',
      type: 'error'
    });
    return;
  }

  try {
    await window.hookUpdateCenter.openExternal(currentYoutubeWatchUrl);
  } catch (error) {
    showModal({
      title: 'Vídeo da atualização',
      message: friendlyError(error, 'Não foi possível abrir o vídeo no navegador.'),
      type: 'error'
    });
  }
}

function showSupportQrModal({ qrSvg = '', url = '' } = {}) {
  const modal = $('#supportQrModal');
  const qr = $('#supportQrCode');
  if (!modal || !qr) return;
  qr.innerHTML = qrSvg || '';
  if (!qrSvg && url) {
    qr.textContent = url;
  }
  modal.classList.remove('hidden');
  $('#supportQrCloseButton')?.focus();
}

function closeSupportQrModal() {
  $('#supportQrModal')?.classList.add('hidden');
  const qr = $('#supportQrCode');
  if (qr) qr.innerHTML = '';
}

function updateDownloadCompactMode() {
  // A barra da Home agora ocupa o lado esquerdo do cabeçalho. Ela não deve
  // redimensionar a tela nem deslocar os controles durante o download.
  document.body.classList.remove('download-compact');
}

function setProgressVisible(visible) {
  const progressArea = $('#homeProgressArea');
  progressArea?.classList.toggle('hidden', !visible);
  progressArea?.setAttribute('aria-hidden', String(!visible));
  updateDownloadCompactMode();
}

function setTestProgressVisible(visible) {
  $('#statusProgressArea')?.classList.toggle('hidden', !visible);
}

function resetVsHookProgress(surface = 'home') {
  const testSurface = surface === 'test';
  const progressBar = $(testSurface ? '#statusProgressBar' : '#progressBar');
  if (progressBar) progressBar.style.width = '0%';
  const progressText = $(testSurface ? '#statusProgressText' : '#progressText');
  if (progressText) progressText.textContent = '0%';
  $(testSurface ? '#statusInstallButton' : '#installButton')?.classList.add('hidden');
}

function updateVsHookProgress(progress, surface = activeUpdateDownloadSurface || 'home') {
  const safeProgress = Math.max(0, Math.min(100, Number(progress) || 0));
  if (surface === 'previous') {
    updatePreviousProgress(safeProgress);
    return;
  }
  const testSurface = surface === 'test';
  const progressBar = $(testSurface ? '#statusProgressBar' : '#progressBar');
  if (progressBar) progressBar.style.width = `${safeProgress}%`;
  const progressText = $(testSurface ? '#statusProgressText' : '#progressText');
  if (progressText) progressText.textContent = `${safeProgress}%`;
  const ready = testSurface
    ? directedDownloadReady : combinedDownloadReady.package;
  if (safeProgress >= 100 && ready) {
    $(testSurface ? '#statusInstallButton' : '#installButton')
      ?.classList.remove('hidden');
  }
}

// A barra do cabecalho vive dentro de #homeView e nunca aparece na aba
// "Atualizacoes anteriores". Cada card mostra a propria barra usando os mesmos
// eventos de progresso do processo principal.
function startPreviousProgress(card, label = 'Preparando...') {
  const area = card?.querySelector('.previous-progress-area');
  if (!area) return;
  activePreviousProgress = area;
  activeUpdateDownloadSurface = 'previous';
  const progressBar = area.querySelector('.progress-bar');
  if (progressBar) {
    progressBar.style.width = '0%';
    // Sem porcentagem ainda: mostra atividade em vez de um numero inventado.
    progressBar.classList.add('previous-progress-indeterminate');
  }
  const progressText = area.querySelector('.previous-progress-text');
  if (progressText) progressText.textContent = label;
  area.classList.remove('hidden');
  area.setAttribute('aria-hidden', 'false');
}

function updatePreviousProgress(progress) {
  const area = activePreviousProgress;
  if (!area) return;
  const progressBar = area.querySelector('.progress-bar');
  if (progressBar) {
    progressBar.classList.remove('previous-progress-indeterminate');
    progressBar.style.width = `${progress}%`;
  }
  const progressText = area.querySelector('.previous-progress-text');
  if (progressText) progressText.textContent = `${progress}%`;
}

function stopPreviousProgress() {
  const area = activePreviousProgress;
  activePreviousProgress = null;
  if (activeUpdateDownloadSurface === 'previous') activeUpdateDownloadSurface = '';
  if (!area) return;
  area.classList.add('hidden');
  area.setAttribute('aria-hidden', 'true');
  const progressBar = area.querySelector('.progress-bar');
  if (progressBar) {
    progressBar.classList.remove('previous-progress-indeterminate');
    progressBar.style.width = '0%';
  }
}

function startVsHookDownload(...args) {
  return runExclusiveUpdateAction(() => startVsHookDownloadImpl(...args));
}

async function startVsHookDownloadImpl(updateOverride = null) {
  try {
    if (!(await ensureLicenseActiveForDownload())) return;
    if (!(await showDownloadDescriptionNotice(updateOverride))) return;
    if (!(await ensureDeviceName())) return;
    activeUpdateDownloadSurface = 'test';
    testDownloadInProgress = true;
    setTestProgressVisible(true);
    resetVsHookProgress('test');
    directedDownloadReady = false;
    const buttons = [$('#statusDownloadButton')].filter(Boolean);
    buttons.forEach((button) => {
      button.disabled = true;
      button.dataset.originalText = button.textContent;
      button.textContent = 'Baixando...';
    });
    const directedInstaller = getInstallerUrlForUpdate(updateOverride);
    if (updateOverride && isTestClientUpdate(updateOverride)) {
      if (!directedInstaller) {
        throw new Error(
          'A atualização de cliente teste está sem o link próprio da Hook Center.'
        );
      }
      // A atualização direcionada pode trazer o pacote completo. Nesse caso,
      // guarda extensão + instalador juntos para o botão Instalar executar o
      // mesmo fluxo seguro da atualização oficial.
      await window.hookUpdateCenter.cacheUpdatePackage({ update: updateOverride });
      directedDownloadReady = true;
      updateVsHookProgress(100, 'test');
      // Conserva exatamente a publicação direcionada que acabou de ser
      // guardada. A referência durável fica no processo principal/Store; o
      // botão Instalar não depende mais do estado online desta tela.
    } else {
      await window.hookUpdateCenter.downloadUpdate(updateOverride ? { update: updateOverride } : undefined);
    }
  } catch (error) {
    showModal({ title: 'Erro no download', message: friendlyError(error, 'Não foi possível baixar a atualização.'), type: 'error' });
  } finally {
    testDownloadInProgress = false;
    [$('#statusDownloadButton')].filter(Boolean).forEach((button) => {
      button.disabled = false;
      button.textContent = button.dataset.originalText || 'Baixar';
      delete button.dataset.originalText;
    });
  }
}

function startCombinedUpdateDownload(...args) {
  return runExclusiveUpdateAction(() => startCombinedUpdateDownloadImpl(...args));
}

async function startCombinedUpdateDownloadImpl() {
  if (!state?.latestUpdate && !state?.hookCenterLatest) {
    showModal({ title: 'Atualizações', message: 'Nenhuma atualização disponível no momento.', type: 'info' });
    return;
  }

  if (!(await ensureLicenseActiveForDownload())) return;
  if (!(await ensureDeviceName())) return;
  if (!(await showDownloadDescriptionNotice())) return;

  const button = $('#downloadButton');
  if (state?.currentPackageInstalled === true) {
    const source = await reinstallSourceModal({
      title: 'Reinstalar esta versão?',
      computerAvailable: state?.currentPackageCached === true
    });
    if (!source) return;
    const downloadingFromInternet = source === 'internet';
    try {
      if (button) {
        button.disabled = true;
        if (downloadingFromInternet) {
          activeUpdateDownloadSurface = 'home';
          combinedDownloadInProgress = true;
          setProgressVisible(true);
          resetVsHookProgress();
          button.textContent = 'Baixando...';
        } else {
          button.textContent = 'Preparando...';
        }
      }
      const result = await window.hookUpdateCenter.installCachedUpdatePackage({ source });
      if (state?.platform === 'darwin') {
        renderState(await window.hookUpdateCenter.getState());
        const centerFirst = result?.action === 'center-first-installer-opened';
        showModal({
          title: centerFirst ? 'Instale a nova Hook Center' : 'Reinstalação pronta',
          message: centerFirst
            ? 'O instalador da nova Hook Center prepara o runtime, o Teleprompt Settings e os temas. Depois de concluí-lo, abra a central nova para ela finalizar a extensão.'
            : 'A extensão foi reinstalada e o instalador da Hook Center foi aberto.',
          type: 'success'
        });
      }
    } catch (error) {
      showModal({ title: 'Erro ao reinstalar', message: friendlyError(error, 'Não foi possível reinstalar esta versão.'), type: 'error' });
      if (button) {
        button.disabled = false;
        button.textContent = 'Reinstalar';
      }
    } finally {
      if (downloadingFromInternet) {
        combinedDownloadInProgress = false;
        if (button) {
          button.disabled = false;
          button.classList.remove('download-progress-active');
          button.style.removeProperty('--download-progress');
          button.textContent = 'Reinstalar';
        }
      }
    }
    return;
  }

  combinedDownloadInProgress = true;
  activeUpdateDownloadSurface = 'home';
  combinedDownloadReady = { package: false, vsHook: false, hookCenter: false };
  setProgressVisible(true);
  resetVsHookProgress();
  if (button) {
    button.disabled = true;
    button.textContent = 'Baixando...';
  }

  try {
    await window.hookUpdateCenter.cacheUpdatePackage();
    combinedDownloadReady = { package: true, vsHook: true, hookCenter: true };
  } catch (error) {
    showModal({ title: 'Erro no download', message: friendlyError(error, 'Não foi possível guardar o instalador e a extensão desta versão.'), type: 'error' });
  } finally {
    combinedDownloadInProgress = false;
    if (button) {
      button.disabled = false;
      button.classList.remove('download-progress-active');
      button.style.removeProperty('--download-progress');
      button.textContent = 'Baixar';
    }
    if (combinedDownloadReady.package) {
      updateVsHookProgress(100);
      const installButton = $('#installButton');
      if (installButton) {
        installButton.textContent = 'Instalar';
        installButton.classList.remove('hidden');
      }
      renderState(await window.hookUpdateCenter.getState());
    }
  }
}

function installCombinedDownloadedUpdates(...args) {
  return runExclusiveUpdateAction(() => installCombinedDownloadedUpdatesImpl(...args));
}

async function installCombinedDownloadedUpdatesImpl() {
  if (!combinedDownloadReady.package) return;
  const confirmed = await confirmModal({
    title: 'Instalar atualização',
    message: 'Feche o REAPER antes de continuar. Se houver uma central nova, ela será instalada primeiro e concluirá automaticamente a extensão, o Teleprompt Settings e os temas quando abrir.',
    type: 'info',
    okText: 'Instalar',
    cancelText: 'Cancelar'
  });
  if (!confirmed) return;

  try {
    const result = await window.hookUpdateCenter.installCachedUpdatePackage();
    if (state?.platform === 'darwin') {
      renderState(await window.hookUpdateCenter.getState());
      setProgressVisible(false);
      resetVsHookProgress();
      const centerFirst = result?.action === 'center-first-installer-opened';
      showModal({
        title: centerFirst ? 'Instale a nova Hook Center' : 'Atualizações prontas',
        message: centerFirst
          ? 'Conclua o instalador da nova Hook Center: ele prepara o runtime, o Teleprompt Settings e os temas antes de abrir o app. Depois, abra a central nova para finalizar a extensão.'
          : 'A extensão foi instalada e o instalador da Hook Center foi aberto.',
        type: 'success'
      });
    }
    combinedDownloadReady = { package: false, vsHook: false, hookCenter: false };
  } catch (error) {
    showModal({ title: 'Erro ao instalar', message: friendlyError(error, 'Não foi possível instalar as atualizações.'), type: 'error' });
  }
}

function installVsHookDownloadedUpdate(...args) {
  return runExclusiveUpdateAction(() => installVsHookDownloadedUpdateImpl(...args));
}

async function installVsHookDownloadedUpdateImpl() {
  const confirmed = await confirmModal({
    title: 'Instalar VS Hook',
    message: 'Feche o REAPER antes de continuar. O Hook Center vai instalar o VS Hook e os arquivos necessários.',
    type: 'info',
    okText: 'Instalar',
    cancelText: 'Cancelar'
  });

  if (!confirmed) return;

  try {
    // O processo principal instala o registro exato salvo no download. Isso
    // continua correto mesmo que a atualização de teste suma ou seja trocada
    // no backend enquanto este modal está aberto.
    const result = await window.hookUpdateCenter.installUpdate();
    if (result.ok && !String(result.action || '').startsWith('center-first-')) {
      renderState(await window.hookUpdateCenter.getState());
      setTestProgressVisible(false);
      resetVsHookProgress('test');
      showModal({ title: 'Instalação concluída', message: `${result.installedVersion || 'VS Hook'} foi instalado com sucesso.`, type: 'success' });
    }
    directedDownloadReady = false;
  } catch (error) {
    showModal({ title: 'Erro ao instalar', message: friendlyError(error, 'Não foi possível instalar a atualização.'), type: 'error' });
  }
}



function getHookRenameFolderPaths() {
  if (Array.isArray(hookRenameFolder?.folderPaths) && hookRenameFolder.folderPaths.length) {
    return hookRenameFolder.folderPaths;
  }
  return hookRenameFolder?.folderPath ? [hookRenameFolder.folderPath] : [];
}

function getHookRenamePayload() {
  const useFolderSuffix = $('#hookRenameUseFolderSuffixCheck')?.checked === true;
  const bulkMode = $('#hookRenameBulkModeCheck')?.checked === true;
  const manualSuffix = $('#hookRenameSuffixInput')?.value || '';
  const suggestedSuffix = hookRenameFolder?.suggestedSuffix || $('#hookRenameSuggestedSuffixInput')?.value || '';
  const folderPaths = getHookRenameFolderPaths();
  return {
    mode: hookRenameMode,
    folderPath: folderPaths[0] || '',
    folderPaths,
    removeText: $('#hookRenameRemoveTextInput')?.value || '',
    removeFolders: $('#hookRenameRemoveFoldersCheck')?.checked === true,
    removeFiles: $('#hookRenameRemoveFilesCheck')?.checked === true,
    suffix: useFolderSuffix ? suggestedSuffix : manualSuffix,
    useFolderSuffix,
    bulkMode
  };
}

function splitHookRenameRemovalTexts(value) {
  return [...new Set(String(value || '').split(',').map((text) => text.trim()).filter(Boolean))];
}

function formatHookRenameSelectedPaths(result) {
  const paths = Array.isArray(result?.folderPaths) ? result.folderPaths : (result?.folderPath ? [result.folderPath] : []);
  if (!paths.length) return 'Escolha uma ou mais pastas para começar.';
  if (!result?.multiple) return paths[0] || '';

  const names = Array.isArray(result.folderNames) && result.folderNames.length
    ? result.folderNames
    : paths.map((item) => item.split(/[\\/]/).filter(Boolean).pop() || item);
  const visible = names.slice(0, 6).join(', ');
  const hidden = Math.max(0, names.length - 6);
  return hidden ? `${visible} + ${hidden} pasta(s)` : visible;
}

function setHookRenameProgress({ percent = 0, current = 0, total = 0, renamed = 0, failed = 0, phase = '' } = {}) {
  const safePercent = Math.max(0, Math.min(100, Number(percent) || 0));
  const bar = $('#hookRenameProgressBar');
  const text = $('#hookRenameProgressText');
  const count = $('#hookRenameProgressCount');
  if (bar) bar.style.width = `${safePercent}%`;
  if (text) text.textContent = `${safePercent}%`;
  if (count) {
    if (phase === 'done') count.textContent = `${renamed} renomeados${failed ? `, ${failed} falharam` : ''}`;
    else count.textContent = total ? `${current}/${total} itens` : 'Preparando...';
  }
}

function resetHookRenameProgress() {
  $('#hookRenameProgressArea')?.classList.add('hidden');
  setHookRenameProgress({ percent: 0, current: 0, total: 0, renamed: 0, failed: 0 });
}

function updateHookRenameControls() {
  const removal = hookRenameMode === 'remove';
  $('#hookRenameAdditionFields')?.classList.toggle('hidden', removal);
  $('#hookRenameRemovalFields')?.classList.toggle('hidden', !removal);
  $('#hookRenameCardTitle').textContent = removal ? 'Remover texto dos nomes' : 'Renomeador de arquivos';
  $('#hookRenamePreviewTitle').textContent = removal ? 'Itens que serão renomeados' : 'Arquivos que serão renomeados';
  $('#hookRenameDescription').textContent = removal
    ? 'Remova uma palavra ou frase dos nomes de pastas e arquivos, incluindo subpastas.'
    : 'Renomeie arquivos com sufixo, prévia antes de executar e modo em massa por nome de pasta.';
  document.querySelectorAll('[data-hook-rename-mode]').forEach((button) => {
    const active = button.dataset.hookRenameMode === hookRenameMode;
    button.classList.toggle('active', active);
    button.setAttribute('aria-pressed', String(active));
  });
  document.querySelectorAll('#toolsRenamePanel button, #toolsRenamePanel input').forEach((control) => {
    control.disabled = hookRenameBusy;
  });
  $('#toolsRenamePanel')?.setAttribute('aria-busy', String(hookRenameBusy));
  const folderPaths = getHookRenameFolderPaths();
  const hasFolder = folderPaths.length > 0;
  const isManyFolders = hookRenameFolder?.multiple === true;
  const useFolderSuffix = $('#hookRenameUseFolderSuffixCheck')?.checked === true;
  const bulkCheck = $('#hookRenameBulkModeCheck');
  const suffixInput = $('#hookRenameSuffixInput');
  const suggestedInput = $('#hookRenameSuggestedSuffixInput');

  if (suffixInput) suffixInput.disabled = hookRenameBusy || useFolderSuffix;
  if (suggestedInput) suggestedInput.value = hookRenameFolder?.suggestedSuffix || '';

  if (bulkCheck) {
    bulkCheck.disabled = hookRenameBusy || !useFolderSuffix || !isManyFolders;
    if (!useFolderSuffix || !isManyFolders) bulkCheck.checked = false;
  }

  const payload = getHookRenamePayload();
  const hasSuffix = !!String(payload.suffix || '').trim();
  const runButton = $('#hookRenameRunButton');
  if (runButton) {
    runButton.textContent = removal ? 'Renomear' : 'Renomear arquivos';
    runButton.disabled = hookRenameBusy || !hasFolder || (removal
      ? !splitHookRenameRemovalTexts(payload.removeText).length || (!payload.removeFolders && !payload.removeFiles)
      : !hasSuffix || !hookRenameLastPreview?.totalOperations);
  }

  const help = $('#hookRenameModeHelp');
  if (help) {
    if (removal) {
      help.textContent = 'Separe os textos por vírgula para removê-los de uma vez. Inclui as pastas escolhidas e todas as subpastas. Ignora diferenças de maiúsculas, acentos e separadores, preservando as extensões. Sem correspondência, nada muda. Nomes vazios, conflitos e atalhos são ignorados.';
    } else if (payload.bulkMode) {
      help.textContent = 'Modo em massa ativo: processa as pastas selecionadas uma por uma, sem entrar em subpastas, renomeando somente MP3, WAV e AIFF com o nome da própria pasta como sufixo.';
    } else if (isManyFolders) {
      help.textContent = 'Você selecionou várias pastas. Marque “Usar nome da pasta como sufixo” para liberar o modo Renomear em massa.';
    } else {
      help.textContent = 'Modo normal: renomeia somente os arquivos da pasta selecionada. Subpastas não são alteradas.';
    }
  }
}

function renderHookRenamePreview(preview = null) {
  hookRenameLastPreview = preview;
  const list = $('#hookRenamePreviewList');
  const summary = $('#hookRenameSummary');
  const badge = $('#hookRenamePreviewBadge');
  if (!list || !summary || !badge) return;

  const total = Number(preview?.totalOperations || 0);
  badge.textContent = String(total);

  if (!preview) {
    summary.textContent = 'Nenhuma prévia gerada ainda.';
    list.innerHTML = '<p class="muted">Escolha uma ou mais pastas e clique em gerar prévia.</p>';
    updateHookRenameControls();
    return;
  }

  const skipped = Number(preview.totalSkipped || 0);
  const scanned = Number(preview.totalScanned || 0);
  const folders = Number(preview.totalFolders || 0);
  const audioText = preview.audioOnly ? ' Somente MP3, WAV e AIFF.' : '';
  const folderText = folders > 1 ? ` ${folders} pasta(s).` : '';
  const itemLabel = preview.mode === 'remove' ? 'item(ns)' : 'arquivo(s)';
  summary.textContent = `${total} ${itemLabel} prontos para renomear.${folderText} ${scanned} ${itemLabel} analisados. ${skipped} ignorado(s).${audioText}`;
  if (preview.mode === 'remove' && skipped) {
    const reasons = { invalid_name: 'nome ficaria vazio ou inválido', target_exists: 'nome de destino já existe', unreadable: 'sem acesso para auditar' };
    summary.textContent += ' ' + Object.entries(preview.skippedSummary || {})
      .map(([reason, count]) => `${count}: ${reasons[reason] || reason}`).join('; ') + '.';
  }

  if (!total) {
    const reason = preview.mode === 'remove'
      ? 'Nenhuma alteração disponível: o texto não foi encontrado nos nomes escolhidos ou os itens precisam de revisão.'
      : preview.bulkMode
      ? 'Nenhum arquivo de áudio MP3, WAV ou AIFF foi encontrado diretamente nas pastas selecionadas.'
      : 'Nenhum arquivo foi encontrado para renomear nesta pasta, ou todos já tinham o sufixo/teriam conflito.';
    list.innerHTML = `<p class="muted">${reason}</p>`;
    updateHookRenameControls();
    return;
  }

  const operations = Array.isArray(preview.operations) ? preview.operations : [];
  const hiddenCount = total - operations.length;
  const renderPreviewItem = (item, grouped = false) => `
    <div class="hook-rename-preview-item${grouped ? ' grouped' : ''}">
      <div>
        <span>${preview.mode === 'remove' ? (item.directory ? 'Pasta · ' : 'Arquivo · ') : ''}${escapeHtml(item.fromName || '')}</span>
        <strong>${escapeHtml(item.toName || '')}</strong>
      </div>
      ${grouped ? '' : `<small>${escapeHtml(item.relativeFolder || '.')}</small>`}
    </div>
  `;
  let operationsHtml = operations.map((item) => renderPreviewItem(item)).join('');

  if (folders > 1) {
    const folderColors = ['#ffd21f', '#25d9ff', '#ff5ea8', '#ff8a2a', '#5dff72', '#b77cff'];
    const groups = new Map();
    operations.forEach((item) => {
      const folderName = String(item.relativeFolder || item.folderName || 'Pasta').trim() || 'Pasta';
      if (!groups.has(folderName)) groups.set(folderName, []);
      groups.get(folderName).push(item);
    });
    operationsHtml = Array.from(groups.entries()).map(([folderName, items], index) => `
      <section class="hook-rename-folder-region" style="--hook-folder-color: ${folderColors[index % folderColors.length]}">
        <header class="hook-rename-folder-header">
          <strong>${escapeHtml(folderName)}</strong>
        </header>
        <div class="hook-rename-folder-items">
          ${items.map((item) => renderPreviewItem(item, true)).join('')}
        </div>
      </section>
    `).join('');
  }

  list.innerHTML = `
    ${operationsHtml}
    ${hiddenCount > 0 ? `<p class="muted hook-rename-preview-limit">Mais ${hiddenCount} ${itemLabel} não aparecem na lista para manter a tela leve.</p>` : ''}
  `;
  updateHookRenameControls();
}

function clearHookRename() {
  if (hookRenameBusy) return;
  hookRenameFolder = null;
  hookRenameLastPreview = null;
  $('#hookRenameFolderLabel').textContent = 'Nenhuma pasta selecionada';
  $('#hookRenameFolderPath').textContent = 'Escolha uma ou mais pastas para começar.';
  $('#hookRenameSuffixInput').value = '';
  $('#hookRenameSuggestedSuffixInput').value = '';
  $('#hookRenameUseFolderSuffixCheck').checked = false;
  $('#hookRenameBulkModeCheck').checked = false;
  $('#hookRenameRemoveTextInput').value = '';
  $('#hookRenameRemoveFoldersCheck').checked = false;
  $('#hookRenameRemoveFilesCheck').checked = false;
  hookRenameSuggestionsKey = '';
  hookRenameSuggestionResizeObserver?.disconnect();
  hookRenameSuggestionCandidates = [];
  hookRenameSuggestionUnreadable = 0;
  $('#hookRenameSuggestions').innerHTML = '<small class="muted">Escolha as pastas para encontrar sugestões.</small>';
  resetHookRenameProgress();
  renderHookRenamePreview(null);
}

function applyHookRenameSelection(result) {
  hookRenameFolder = result;
  hookRenameLastPreview = null;
  hookRenameSuggestionsKey = '';
  hookRenameSuggestionResizeObserver?.disconnect();
  hookRenameSuggestionCandidates = [];
  hookRenameSuggestionUnreadable = 0;
  $('#hookRenameSuggestions').innerHTML = '<small class="muted">Aguardando auditoria dos nomes...</small>';
  $('#hookRenameFolderLabel').textContent = result.folderName || 'Pasta selecionada';
  $('#hookRenameFolderPath').textContent = formatHookRenameSelectedPaths(result);
  $('#hookRenameSuggestedSuffixInput').value = result.suggestedSuffix || '';
  $('#hookRenameBulkModeCheck').checked = false;
  resetHookRenameProgress();
  renderHookRenamePreview(null);
  updateHookRenameControls();
}

async function selectManyHookRenameFolders() {
  if (hookRenameBusy) return;
  hookRenameBusy = true;
  updateHookRenameControls();
  try {
    const result = await window.hookUpdateCenter.selectManyHookRenameFolders();
    if (result?.ok) applyHookRenameSelection(result);
  } finally {
    hookRenameBusy = false;
    updateHookRenameControls();
  }
  await loadHookRenameSuggestions();
}

function animateHookRenameSuggestions(buttons) {
  hookRenameSuggestionResizeObserver?.disconnect();
  const update = () => {
    for (const { button, viewport, text } of buttons) {
      const overflow = Math.max(0, text.scrollWidth - viewport.clientWidth);
      const animate = viewport.clientWidth > 0 && overflow > 1;
      button.classList.toggle('is-overflowing', animate);
      text.style.setProperty('--rename-marquee-distance', `${-overflow}px`);
      text.style.setProperty('--rename-marquee-duration', `${Math.max(6, overflow / 24 + 3)}s`);
    }
  };
  if (typeof ResizeObserver === 'function') {
    hookRenameSuggestionResizeObserver = new ResizeObserver(update);
    for (const { viewport } of buttons) hookRenameSuggestionResizeObserver.observe(viewport);
  }
  // Also measure once without needing any perpetual polling/timer.
  if (typeof requestAnimationFrame === 'function') requestAnimationFrame(update);
}

function renderHookRenameSuggestions() {
  const area = $('#hookRenameSuggestions');
  const chosen = new Set(splitHookRenameRemovalTexts($('#hookRenameRemoveTextInput')?.value));
  const suggestions = hookRenameSuggestionCandidates.filter((item) => !chosen.has(item.text)).slice(0, 5);
  const emptyMessage = hookRenameSuggestionCandidates.length
    ? 'Todas as sugestões disponíveis foram adicionadas.' : 'Nenhum texto repetido foi encontrado.';
  area.innerHTML = `<small class="muted">${suggestions.length ? 'Textos repetidos — clique para adicionar:' : emptyMessage}${hookRenameSuggestionUnreadable ? ` ${hookRenameSuggestionUnreadable} item(ns) sem acesso.` : ''}</small>`;
  const marqueeButtons = [];
  for (const suggestion of suggestions) {
    const button = document.createElement('button');
    button.type = 'button';
    button.className = 'secondary-button hook-rename-suggestion';
    button.disabled = hookRenameBusy;
    button.title = `${suggestion.text} — encontrado em ${suggestion.count} nomes`;
    button.setAttribute('aria-label', button.title);
    const viewport = document.createElement('span');
    viewport.className = 'hook-rename-suggestion-viewport';
    const text = document.createElement('span');
    text.className = 'hook-rename-suggestion-text';
    text.textContent = suggestion.text;
    viewport.appendChild(text);
    const count = document.createElement('span');
    count.className = 'hook-rename-suggestion-count';
    count.textContent = `(${suggestion.count})`;
    button.appendChild(viewport);
    button.appendChild(count);
    button.addEventListener('click', () => {
      if (hookRenameBusy) return;
      const input = $('#hookRenameRemoveTextInput');
      const texts = splitHookRenameRemovalTexts(input.value);
      if (!texts.includes(suggestion.text)) texts.push(suggestion.text);
      input.value = texts.join(', ');
      renderHookRenamePreview(null);
      resetHookRenameProgress();
      renderHookRenameSuggestions();
    });
    area.appendChild(button);
    marqueeButtons.push({ button, viewport, text });
  }
  animateHookRenameSuggestions(marqueeButtons);
}

async function loadHookRenameSuggestions() {
  const folderPaths = getHookRenameFolderPaths();
  if (hookRenameMode !== 'remove' || hookRenameBusy || !folderPaths.length) return;
  const selectionKey = JSON.stringify(folderPaths);
  if (hookRenameSuggestionsKey === selectionKey) return;
  const area = $('#hookRenameSuggestions');
  hookRenameBusy = true;
  updateHookRenameControls();
  hookRenameSuggestionResizeObserver?.disconnect();
  area.innerHTML = '<small class="muted">Auditando nomes de pastas e arquivos...</small>';
  try {
    const result = await window.hookUpdateCenter.suggestHookRename({ folderPaths });
    hookRenameSuggestionsKey = selectionKey;
    hookRenameSuggestionCandidates = result?.suggestions || [];
    hookRenameSuggestionUnreadable = result?.unreadable || 0;
    renderHookRenameSuggestions();
  } catch (error) {
    area.textContent = friendlyError(error, 'Não foi possível auditar as sugestões. Você pode digitar o texto manualmente.');
  } finally {
    hookRenameBusy = false;
    updateHookRenameControls();
  }
}

async function generateHookRenamePreview() {
  if (hookRenameBusy) return;
  const folderPaths = getHookRenameFolderPaths();
  if (!folderPaths.length) {
    showModal({ title: 'Hook Rename', message: 'Escolha uma pasta primeiro.', type: 'error' });
    return;
  }
  const payload = getHookRenamePayload();
  const removal = payload.mode === 'remove';
  if (removal && (!splitHookRenameRemovalTexts(payload.removeText).length || (!payload.removeFolders && !payload.removeFiles))) {
    showModal({ title: 'Hook Rename', message: 'Digite o texto e marque se deseja remover do nome da pasta, do arquivo, ou ambos.', type: 'error' });
    return;
  }
  if (!removal && hookRenameFolder?.multiple && !payload.bulkMode) {
    showModal({ title: 'Hook Rename', message: 'Para várias pastas, marque “Usar nome da pasta como sufixo” e ative “Renomear em massa”.', type: 'error' });
    return;
  }
  if (!removal && payload.bulkMode && !payload.useFolderSuffix) {
    showModal({ title: 'Hook Rename', message: 'O modo em massa só funciona usando o nome da pasta como sufixo.', type: 'error' });
    return;
  }
  if (!removal && !String(payload.suffix || '').trim()) {
    showModal({ title: 'Hook Rename', message: 'Digite um sufixo ou marque para usar o nome da pasta.', type: 'error' });
    return;
  }

  const button = $('#hookRenamePreviewButton');
  try {
    hookRenameBusy = true;
    updateHookRenameControls();
    button.textContent = 'Auditando...';
    const preview = await window.hookUpdateCenter.previewHookRename(payload);
    renderHookRenamePreview(preview);
  } catch (error) {
    hookRenameLastPreview = null;
    updateHookRenameControls();
    showModal({ title: 'Hook Rename', message: friendlyError(error, 'Não foi possível gerar a prévia.'), type: 'error' });
  } finally {
    hookRenameBusy = false;
    button.textContent = 'Gerar prévia';
    updateHookRenameControls();
  }
}

async function runHookRename() {
  if (hookRenameBusy) return;
  const removal = hookRenameMode === 'remove';
  if (!hookRenameLastPreview || (!removal && !hookRenameLastPreview.totalOperations)) {
    await generateHookRenamePreview();
    if (!hookRenameLastPreview || (!removal && !hookRenameLastPreview.totalOperations)) return;
  }

  const payload = getHookRenamePayload();
  if (removal) payload.auditToken = hookRenameLastPreview.auditToken;
  hookRenameBusy = true;
  updateHookRenameControls();
  const confirmed = await confirmModal({
    title: removal ? 'Remover texto dos nomes' : 'Renomear arquivos',
    message: removal
      ? `Remover “${payload.removeText}” dos nomes auditados? ${hookRenameLastPreview.totalOperations} item(ns) serão renomeados. Inclui as pastas selecionadas e suas subpastas, conforme as opções marcadas. O conteúdo dos arquivos não será apagado. Renomear pode afetar referências em projetos que usam esses arquivos.`
      : payload.bulkMode
      ? `O Hook Rename vai renomear ${hookRenameLastPreview.totalOperations} arquivo(s) de áudio em ${hookRenameLastPreview.totalFolders || payload.folderPaths.length} pasta(s), sem entrar em subpastas, usando o nome de cada pasta como sufixo.`
      : `O Hook Rename vai renomear ${hookRenameLastPreview.totalOperations} arquivo(s) na pasta selecionada.`,
    type: 'info',
    okText: 'Renomear',
    cancelText: 'Cancelar'
  });

  if (!confirmed) {
    hookRenameBusy = false;
    updateHookRenameControls();
    return;
  }

  const runButton = $('#hookRenameRunButton');
  const previewButton = $('#hookRenamePreviewButton');
  try {
    $('#hookRenameProgressArea')?.classList.remove('hidden');
    setHookRenameProgress({ percent: 0, current: 0, total: hookRenameLastPreview.totalOperations });
    runButton.disabled = true;
    previewButton.disabled = true;
    const result = await window.hookUpdateCenter.runHookRename(payload);
    let message = removal
      ? `${result.renamedFiles || 0} arquivos e ${result.renamedFolders || 0} pastas alteradas.`
      : `${result.renamed || 0} arquivo(s) renomeado(s). ${result.totalSkipped || 0} ignorado(s).`;
    if (result.failed) message += ` ${result.failed} item(ns) não puderam ser alterados.`;
    if (removal && result.totalSkipped) message += ` ${result.totalSkipped} item(ns) ignorados por conflitos, nomes inválidos ou falta de acesso.`;
    if (result.errors?.length) message += '\n' + result.errors.slice(0, 3).map((error) => `${error.fromName}: ${error.message}`).join('\n');
    showModal({ title: result.failed ? 'Hook Rename concluído com avisos' : 'Hook Rename concluído', message, type: result.failed ? 'info' : 'success' });
    hookRenameLastPreview = null;
    if (removal) {
      // Selected root folders may have changed names too; retain their new
      // paths so a second operation does not target nonexistent old paths.
      const folderPaths = result.folderPaths || payload.folderPaths;
      const folderNames = folderPaths.map((value) => value.split(/[\\/]/).filter(Boolean).pop());
      applyHookRenameSelection({ folderPaths, folderPath: folderPaths[0], folderNames,
        multiple: folderPaths.length > 1,
        folderName: folderPaths.length > 1 ? `${folderPaths.length} pastas selecionadas` : folderNames[0],
        suggestedSuffix: result.suggestedSuffix || (folderPaths.length > 1 ? 'Nome de cada pasta' : `_${folderNames[0]}`) });
    } else {
      hookRenameBusy = false;
      await generateHookRenamePreview();
    }
  } catch (error) {
    if (removal) renderHookRenamePreview(null);
    showModal({ title: 'Erro ao renomear', message: friendlyError(error, 'Não foi possível renomear os arquivos.'), type: 'error' });
  } finally {
    hookRenameBusy = false;
    runButton.disabled = false;
    previewButton.disabled = false;
    updateHookRenameControls();
  }
  if (removal) await loadHookRenameSuggestions();
}

function setupHookRename() {
  document.querySelectorAll('[data-hook-rename-mode]').forEach((button) => {
    button.addEventListener('click', async () => {
      if (hookRenameBusy || hookRenameMode === button.dataset.hookRenameMode) return;
      hookRenameMode = button.dataset.hookRenameMode;
      resetHookRenameProgress();
      renderHookRenamePreview(null);
      await loadHookRenameSuggestions();
    });
  });
  ['hookRenameRemoveTextInput', 'hookRenameRemoveFoldersCheck', 'hookRenameRemoveFilesCheck'].forEach((id) => {
    $('#' + id)?.addEventListener(id.endsWith('Input') ? 'input' : 'change', () => {
      renderHookRenamePreview(null);
      resetHookRenameProgress();
      if (id.endsWith('Input') && hookRenameSuggestionsKey) renderHookRenameSuggestions();
    });
  });
  $('#hookRenameSelectManyFoldersButton')?.addEventListener('click', async () => {
    try { await selectManyHookRenameFolders(); } catch (error) { showModal({ title: 'Hook Rename', message: friendlyError(error, 'Não foi possível escolher as pastas.'), type: 'error' }); }
  });
  $('#hookRenamePreviewButton')?.addEventListener('click', generateHookRenamePreview);
  $('#hookRenameRunButton')?.addEventListener('click', runHookRename);
  $('#hookRenameClearButton')?.addEventListener('click', clearHookRename);

  $('#hookRenameUseFolderSuffixCheck')?.addEventListener('change', () => {
    hookRenameLastPreview = null;
    renderHookRenamePreview(null);
    updateHookRenameControls();
  });
  $('#hookRenameBulkModeCheck')?.addEventListener('change', () => {
    hookRenameLastPreview = null;
    renderHookRenamePreview(null);
    updateHookRenameControls();
  });
  $('#hookRenameSuffixInput')?.addEventListener('input', () => {
    hookRenameLastPreview = null;
    renderHookRenamePreview(null);
    updateHookRenameControls();
  });

  window.hookUpdateCenter.onHookRenameProgress?.((progress) => {
    $('#hookRenameProgressArea')?.classList.remove('hidden');
    setHookRenameProgress(progress || {});
  });

  updateHookRenameControls();
}

function formatCreateProjectDuration(value) {
  const totalSeconds = Math.max(0, Math.round(Number(value) || 0));
  const hours = Math.floor(totalSeconds / 3600);
  const minutes = Math.floor((totalSeconds % 3600) / 60);
  const seconds = totalSeconds % 60;
  return hours
    ? `${hours}:${String(minutes).padStart(2, '0')}:${String(seconds).padStart(2, '0')}`
    : `${minutes}:${String(seconds).padStart(2, '0')}`;
}

function setCreateProjectProgress({ percent = 0, current = 0, total = 0, phase = '', currentFile = '' } = {}) {
  const safePercent = Math.max(0, Math.min(100, Number(percent) || 0));
  const bar = $('#createProjectProgressBar');
  const text = $('#createProjectProgressText');
  const count = $('#createProjectProgressCount');
  if (bar) bar.style.width = `${safePercent}%`;
  if (text) text.textContent = `${safePercent}%`;
  if (!count) return;
  if (phase === 'copying') count.textContent = `Copiando para Media: ${current}/${total}${currentFile ? ` · ${currentFile}` : ''}`;
  else if (phase === 'writing') count.textContent = 'Escrevendo o projeto do REAPER...';
  else if (phase === 'done') count.textContent = 'Projeto concluído';
  else if (phase === 'audit-done') count.textContent = `${current || total} arquivo(s) analisado(s)`;
  else if (total) count.textContent = `${current}/${total}${currentFile ? ` · ${currentFile}` : ''}`;
  else count.textContent = 'Preparando auditoria...';
}

function getCreateProjectFolderPaths() {
  return Array.isArray(createProjectFolders?.folderPaths) ? createProjectFolders.folderPaths : [];
}

function invalidateCreateProjectAudit() {
  createProjectAudit = null;
  renderCreateProjectAudit(null);
}

function updateCreateProjectControls() {
  const hasFolders = getCreateProjectFolderPaths().length > 0;
  const hasDestination = Boolean(createProjectDestination?.filePath);
  const auditButton = $('#createProjectAuditButton');
  const runButton = $('#createProjectRunButton');
  const folderButton = $('#createProjectSelectFoldersButton');
  const destinationButton = $('#createProjectSelectDestinationButton');
  const clearDestinationButton = $('#createProjectClearDestinationButton');
  const clearFoldersButton = $('#createProjectClearButton');
  if (auditButton) auditButton.disabled = createProjectBusy || !hasFolders;
  if (runButton) runButton.disabled = createProjectBusy || !hasDestination || !createProjectAudit?.validSongCount;
  if (folderButton) folderButton.disabled = createProjectBusy;
  if (destinationButton) destinationButton.disabled = createProjectBusy;
  if (clearDestinationButton) clearDestinationButton.disabled = createProjectBusy || !hasDestination;
  if (clearFoldersButton) clearFoldersButton.disabled = createProjectBusy || !hasFolders;
}

function renderCreateProjectSelection() {
  const folderPaths = getCreateProjectFolderPaths();
  const folderNames = Array.isArray(createProjectFolders?.folderNames) ? createProjectFolders.folderNames : [];
  const visibleNames = folderNames.slice(0, 6).join(', ');
  const hiddenNames = Math.max(0, folderNames.length - 6);
  const heroName = $('#createProjectHeroName');
  const projectName = String(createProjectDestination?.fileName || '').replace(/\.rpp$/i, '');
  if (heroName) {
    heroName.textContent = projectName || 'Escolha um projeto';
    heroName.title = createProjectDestination?.filePath || 'Escolha o nome e o local do arquivo .RPP';
    heroName.classList.toggle('is-empty', !projectName);
  }
  $('#createProjectDestinationLabel').textContent = createProjectDestination?.fileName || 'Nenhum arquivo escolhido';
  $('#createProjectDestinationPath').textContent = createProjectDestination?.filePath || 'Escolha o nome e o local do arquivo .rpp.';
  $('#createProjectFoldersLabel').textContent = folderPaths.length
    ? `${folderPaths.length} pasta(s) selecionada(s)`
    : 'Nenhuma pasta selecionada';
  $('#createProjectFoldersPath').textContent = folderPaths.length
    ? `${visibleNames}${hiddenNames ? ` + ${hiddenNames} pasta(s)` : ''}`
    : 'Cada pasta selecionada representa uma música.';
  updateCreateProjectControls();
}

function renderCreateProjectAudit(audit) {
  const badge = $('#createProjectAuditBadge');
  const summary = $('#createProjectAuditSummary');
  const list = $('#createProjectAuditList');
  if (!badge || !summary || !list) return;
  badge.textContent = `${Number(audit?.validSongCount || 0)} música(s)`;
  if (!audit) {
    summary.textContent = 'Selecione as pastas e clique em auditar arquivos.';
    list.innerHTML = '<p class="muted">As pistas, os arquivos e a duração de cada região aparecerão aqui antes da criação.</p>';
    updateCreateProjectControls();
    return;
  }

  const warningCount = Number(audit.emptyFolders?.length || 0) + Number(audit.skippedFiles?.length || 0);
  const auditGroups = Array.isArray(audit.groups) ? audit.groups : [];
  summary.textContent = `${audit.validSongCount} música(s), ${audit.tracks.length} pista(s) em ${auditGroups.length} grupo(s) e ${audit.totalIncludedFiles} item(ns). Duração total aproximada: ${formatCreateProjectDuration(audit.totalDuration)}.${warningCount ? ` ${warningCount} aviso(s) para revisar.` : ''}`;
  const trackHtml = auditGroups.map((group) => `
    <section class="create-project-track-group" style="--create-project-group-color: ${escapeHtml(group.colorHex || '#7d8cff')}">
      <header>
        <span class="create-project-group-color" aria-hidden="true"></span>
        <strong>${escapeHtml(group.name)}</strong>
        <small>${group.tracks.length} pista(s)</small>
      </header>
      <div class="create-project-track-cloud">
        ${group.tracks.map((track) => `
          <span class="create-project-track-chip${track.unknownFileCount > 0 ? ' unknown' : ''}" title="${track.fileCount} arquivo(s) em ${track.songCount} música(s)">
            ${escapeHtml(track.name)} · ${track.fileCount}
          </span>
        `).join('')}
      </div>
    </section>
  `).join('');
  const songsHtml = audit.songs.map((song, index) => {
    const adjustment = song.nameWasAdjusted
      ? `<small class="create-project-name-adjustment">Pasta “${escapeHtml(song.sourceFolderName)}” → região “${escapeHtml(song.name)}”</small>`
      : `<small>Região: ${escapeHtml(song.name)}</small>`;
    return `
      <article class="create-project-song">
        <header><strong>${index + 1}. ${escapeHtml(song.name)}</strong><span>${formatCreateProjectDuration(song.duration)}</span></header>
        ${adjustment}
        <small>${song.files.length} arquivo(s)</small>
      </article>
    `;
  }).join('');
  const unknownFiles = audit.songs.flatMap((song) => song.files.filter((file) => !file.recognized).map((file) => ({ ...file, songName: song.name })));
  const unknownHtml = unknownFiles.length ? `
    <div class="create-project-warning">
      <strong>${unknownFiles.length} arquivo(s) serão colocados na pista Out</strong>
      <small>${unknownFiles.slice(0, 8).map((file) => `${escapeHtml(file.fileName)} (${escapeHtml(file.songName)})`).join(' · ')}${unknownFiles.length > 8 ? ` · +${unknownFiles.length - 8}` : ''}</small>
    </div>
  ` : '';
  const emptyHtml = (audit.emptyFolders || []).map((item) => `
    <div class="create-project-warning"><strong>${escapeHtml(item.folderName)}</strong><small>${escapeHtml(item.reason)}</small></div>
  `).join('');
  const skippedHtml = audit.skippedFiles?.length ? `
    <div class="create-project-warning"><strong>${audit.skippedFiles.length} arquivo(s) ignorado(s)</strong><small>Arquivos fora de WAV, AIFF e MP3 ou que não puderam ter a duração lida não entram no projeto.</small></div>
  ` : '';

  list.innerHTML = `
    <div class="create-project-stats">
      <div class="create-project-stat"><strong>${audit.validSongCount}</strong><span>Músicas</span></div>
      <div class="create-project-stat"><strong>${audit.tracks.length}</strong><span>Pistas</span></div>
      <div class="create-project-stat"><strong>${audit.totalIncludedFiles}</strong><span>Itens</span></div>
    </div>
    <div class="create-project-track-groups">${trackHtml}</div>
    ${songsHtml}
    ${unknownHtml}${emptyHtml}${skippedHtml}
  `;
  updateCreateProjectControls();
}

async function selectCreateProjectDestination() {
  const result = await window.hookUpdateCenter.selectCreateProjectDestination();
  if (result?.exists) {
    showModal({
      title: 'Create Project',
      message: 'Não é possível criar este projeto. Já existe outro projeto com esse nome nessa pasta.',
      type: 'error'
    });
    return;
  }
  if (!result?.ok) return;
  createProjectDestination = result;
  renderCreateProjectSelection();
}

async function selectCreateProjectFolders() {
  const result = await window.hookUpdateCenter.selectCreateProjectFolders();
  if (!result?.ok) return;
  createProjectFolders = result;
  invalidateCreateProjectAudit();
  $('#createProjectProgressArea')?.classList.add('hidden');
  setCreateProjectProgress();
  renderCreateProjectSelection();
}

async function auditCreateProject() {
  const folderPaths = getCreateProjectFolderPaths();
  if (!folderPaths.length || createProjectBusy) return;
  const button = $('#createProjectAuditButton');
  createProjectBusy = true;
  createProjectAudit = null;
  renderCreateProjectAudit(null);
  $('#createProjectProgressArea')?.classList.remove('hidden');
  setCreateProjectProgress();
  updateCreateProjectControls();
  try {
    if (button) button.textContent = 'Auditando...';
    const audit = await window.hookUpdateCenter.auditCreateProject({ folderPaths });
    createProjectAudit = audit;
    renderCreateProjectAudit(audit);
    if (!audit.validSongCount) {
      const firstReason = audit.skippedFiles?.[0]?.reason || audit.emptyFolders?.[0]?.reason || 'Nenhum áudio compatível foi encontrado.';
      const message = audit.totalAudioFiles
        ? `${audit.totalAudioFiles} arquivo(s) de áudio foram encontrados, mas nenhum pôde entrar no projeto. ${firstReason}`
        : firstReason;
      showModal({ title: 'Create Project', message, type: 'error' });
    }
  } catch (error) {
    showModal({ title: 'Erro na auditoria', message: friendlyError(error, 'Não foi possível analisar as pastas.'), type: 'error' });
  } finally {
    createProjectBusy = false;
    if (button) button.textContent = 'Auditar arquivos';
    updateCreateProjectControls();
  }
}

async function runCreateProject() {
  if (createProjectBusy) return;
  if (!createProjectAudit?.validSongCount) await auditCreateProject();
  if (!createProjectAudit?.validSongCount || !createProjectDestination?.filePath) return;
  const confirmed = await confirmModal({
    title: 'Criar projeto do REAPER',
    message: `Serão criadas ${createProjectAudit.tracks.length + (createProjectAudit.groups?.length || 0)} pista(s), ${createProjectAudit.validSongCount} região(ões) e ${createProjectAudit.totalIncludedFiles} item(ns). Os áudios serão copiados para a pasta Media ao lado de “${createProjectDestination.fileName}”.`,
    type: 'info',
    okText: 'Criar projeto',
    cancelText: 'Voltar'
  });
  if (!confirmed) return;

  const button = $('#createProjectRunButton');
  createProjectBusy = true;
  $('#createProjectProgressArea')?.classList.remove('hidden');
  setCreateProjectProgress();
  updateCreateProjectControls();
  try {
    if (button) button.textContent = 'Criando...';
    const result = await window.hookUpdateCenter.runCreateProject({
      destinationPath: createProjectDestination.filePath,
      folderPaths: getCreateProjectFolderPaths()
    });
    createProjectDestination = null;
    createProjectFolders = null;
    createProjectAudit = null;
    $('#createProjectProgressArea')?.classList.add('hidden');
    setCreateProjectProgress();
    renderCreateProjectSelection();
    renderCreateProjectAudit(null);
    const shouldOpen = await confirmModal({
      title: 'Projeto criado com sucesso',
      message: `${result.fileName} foi criado com ${result.trackCount} pista(s), ${result.regionCount} região(ões) e ${result.itemCount} item(ns). ${result.copiedMediaCount} áudio(s) foram copiados para a pasta Media${result.reusedMediaCount ? ` e ${result.reusedMediaCount} cópia(s) existente(s) foram reutilizadas` : ''}.`,
      type: 'success',
      okText: 'Abrir no REAPER',
      cancelText: 'Agora não'
    });
    if (shouldOpen) await window.hookUpdateCenter.openCreateProject({ filePath: result.destinationPath });
  } catch (error) {
    showModal({ title: 'Erro ao criar projeto', message: friendlyError(error, 'Não foi possível criar o projeto do REAPER.'), type: 'error' });
  } finally {
    createProjectBusy = false;
    if (button) button.textContent = 'Criar projeto';
    updateCreateProjectControls();
  }
}

function clearCreateProjectDestination() {
  if (createProjectBusy) return;
  createProjectDestination = null;
  renderCreateProjectSelection();
}

function clearCreateProjectFolders() {
  if (createProjectBusy) return;
  createProjectFolders = null;
  createProjectAudit = null;
  $('#createProjectProgressArea')?.classList.add('hidden');
  setCreateProjectProgress();
  renderCreateProjectSelection();
  renderCreateProjectAudit(null);
}

function setupCreateProject() {
  $('#createProjectSelectDestinationButton')?.addEventListener('click', async () => {
    try { await selectCreateProjectDestination(); } catch (error) { showModal({ title: 'Create Project', message: friendlyError(error, 'Não foi possível escolher o destino.'), type: 'error' }); }
  });
  $('#createProjectSelectFoldersButton')?.addEventListener('click', async () => {
    try { await selectCreateProjectFolders(); } catch (error) { showModal({ title: 'Create Project', message: friendlyError(error, 'Não foi possível escolher as pastas.'), type: 'error' }); }
  });
  $('#createProjectClearDestinationButton')?.addEventListener('click', clearCreateProjectDestination);
  $('#createProjectAuditButton')?.addEventListener('click', auditCreateProject);
  $('#createProjectRunButton')?.addEventListener('click', runCreateProject);
  $('#createProjectClearButton')?.addEventListener('click', clearCreateProjectFolders);
  window.hookUpdateCenter.onCreateProjectProgress?.((progress) => {
    $('#createProjectProgressArea')?.classList.remove('hidden');
    setCreateProjectProgress(progress || {});
  });
  renderCreateProjectSelection();
  renderCreateProjectAudit(null);
}

function getAddProjectFolderPaths() {
  return Array.isArray(addProjectFolders?.folderPaths) ? addProjectFolders.folderPaths : [];
}

function setAddProjectProgress({ percent = 0, current = 0, total = 0, phase = '', currentFile = '' } = {}) {
  const safePercent = Math.max(0, Math.min(100, Number(percent) || 0));
  const bar = $('#addProjectProgressBar');
  const text = $('#addProjectProgressText');
  const count = $('#addProjectProgressCount');
  if (bar) bar.style.width = `${safePercent}%`;
  if (text) text.textContent = `${safePercent}%`;
  if (!count) return;
  if (phase === 'copying') count.textContent = `Copiando para Media: ${current}/${total}${currentFile ? ` · ${currentFile}` : ''}`;
  else if (phase === 'writing') count.textContent = 'Atualizando o arquivo .RPP...';
  else if (phase === 'done') count.textContent = 'Músicas adicionadas';
  else if (phase === 'audit-done') count.textContent = `${current || total} arquivo(s) analisado(s)`;
  else if (total) count.textContent = `${current}/${total}${currentFile ? ` · ${currentFile}` : ''}`;
  else count.textContent = 'Preparando auditoria...';
}

function invalidateAddProjectAudit() {
  addProjectAudit = null;
  renderAddProjectAudit(null);
}

function updateAddProjectControls() {
  const hasProject = Boolean(addProjectFile?.filePath);
  const hasFolders = getAddProjectFolderPaths().length > 0;
  const readyToAudit = hasProject && hasFolders;
  const auditButton = $('#addProjectAuditButton');
  const runButton = $('#addProjectRunButton');
  const projectButton = $('#addProjectSelectProjectButton');
  const foldersButton = $('#addProjectSelectFoldersButton');
  const clearProjectButton = $('#addProjectClearProjectButton');
  const clearFoldersButton = $('#addProjectClearButton');
  if (auditButton) auditButton.disabled = addProjectBusy || !readyToAudit;
  if (runButton) runButton.disabled = addProjectBusy || !addProjectAudit?.validSongCount;
  if (projectButton) projectButton.disabled = addProjectBusy;
  if (foldersButton) foldersButton.disabled = addProjectBusy;
  if (clearProjectButton) clearProjectButton.disabled = addProjectBusy || (!hasProject && !hasFolders && !addProjectAudit);
  if (clearFoldersButton) clearFoldersButton.disabled = addProjectBusy || !hasFolders;
}

function renderAddProjectSelection() {
  const folderPaths = getAddProjectFolderPaths();
  const folderNames = Array.isArray(addProjectFolders?.folderNames) ? addProjectFolders.folderNames : [];
  const visibleNames = folderNames.slice(0, 6).join(', ');
  const hiddenNames = Math.max(0, folderNames.length - 6);
  const heroName = $('#addProjectHeroName');
  const projectName = String(addProjectFile?.fileName || '').replace(/\.rpp$/i, '');
  if (heroName) {
    heroName.textContent = projectName || 'Escolha um projeto';
    heroName.title = addProjectFile?.filePath || 'Escolha o projeto .RPP que receberá as músicas';
    heroName.classList.toggle('is-empty', !projectName);
  }
  $('#addProjectFileLabel').textContent = addProjectFile?.fileName || 'Nenhum projeto escolhido';
  $('#addProjectFilePath').textContent = addProjectFile?.filePath || 'Escolha o arquivo .rpp que receberá as músicas.';
  $('#addProjectFoldersLabel').textContent = folderPaths.length
    ? `${folderPaths.length} pasta(s) selecionada(s)`
    : 'Nenhuma pasta selecionada';
  $('#addProjectFoldersPath').textContent = folderPaths.length
    ? `${visibleNames}${hiddenNames ? ` + ${hiddenNames} pasta(s)` : ''}`
    : 'Cada pasta selecionada representa uma música nova.';
  updateAddProjectControls();
}

function renderAddProjectAudit(audit) {
  const badge = $('#addProjectAuditBadge');
  const summary = $('#addProjectAuditSummary');
  const list = $('#addProjectAuditList');
  if (!badge || !summary || !list) return;
  badge.textContent = `${Number(audit?.validSongCount || 0)} música(s)`;
  if (!audit) {
    summary.textContent = 'Escolha o projeto e as pastas para iniciar a auditoria.';
    list.innerHTML = '<p class="muted">Aqui aparecerão as pistas reutilizadas, as novas pistas e o ponto de inclusão.</p>';
    updateAddProjectControls();
    return;
  }

  summary.textContent = `${audit.validSongCount} música(s) entrarão em ${formatCreateProjectDuration(audit.appendStart)}. ${audit.reusedTrackCount} pista(s) reutilizada(s) e ${audit.newTrackCount} pista(s) nova(s).`;
  const groupHtml = (audit.groups || []).map((group) => `
    <section class="create-project-track-group" style="--create-project-group-color: ${escapeHtml(group.colorHex || '#7d8cff')}">
      <header>
        <span class="create-project-group-color" aria-hidden="true"></span>
        <strong>${escapeHtml(group.name)}</strong>
        <small>${group.tracks.length} pista(s)</small>
      </header>
      <div class="create-project-track-cloud">
        ${group.tracks.map((track) => `
          <span class="create-project-track-chip add-project-track-${track.action}" title="${track.action === 'reuse' ? `Usará a pista existente ${escapeHtml(track.existingTrackName || track.name)}` : `Criará a pista no grupo ${escapeHtml(track.groupName)}`}">
            ${track.action === 'reuse' ? 'Reutilizar' : 'Criar'} · ${escapeHtml(track.name)}
          </span>
        `).join('')}
      </div>
    </section>
  `).join('');
  const songsHtml = (audit.songs || []).map((song, index) => `
    <article class="create-project-song">
      <header><strong>${index + 1}. ${escapeHtml(song.name)}</strong><span>${formatCreateProjectDuration(song.duration)}</span></header>
      <small>Região em ${formatCreateProjectDuration(song.start)} · ${song.files.length} arquivo(s)</small>
    </article>
  `).join('');
  const warnings = [
    ...(audit.emptyFolders || []).map((item) => `${item.folderName}: ${item.reason}`),
    ...(audit.skippedFiles || []).map((item) => `${item.fileName}: ${item.reason}`)
  ];
  const warningsHtml = warnings.length ? `
    <div class="create-project-warning"><strong>${warnings.length} aviso(s)</strong><small>${warnings.slice(0, 6).map(escapeHtml).join(' · ')}${warnings.length > 6 ? ` · +${warnings.length - 6}` : ''}</small></div>
  ` : '';
  list.innerHTML = `
    <div class="create-project-stats add-project-stats">
      <div class="create-project-stat"><strong>${audit.reusedTrackCount}</strong><span>Reutilizadas</span></div>
      <div class="create-project-stat"><strong>${audit.newTrackCount}</strong><span>Novas pistas</span></div>
      <div class="create-project-stat"><strong>${audit.totalIncludedFiles}</strong><span>Novos itens</span></div>
    </div>
    <div class="create-project-track-groups">${groupHtml}</div>
    ${songsHtml}${warningsHtml}
  `;
  updateAddProjectControls();
}

async function selectAddProjectFile() {
  const result = await window.hookUpdateCenter.selectAddProjectFile();
  if (!result?.ok) return;
  addProjectFile = result;
  invalidateAddProjectAudit();
  $('#addProjectProgressArea')?.classList.add('hidden');
  renderAddProjectSelection();
}

async function selectAddProjectFolders() {
  const result = await window.hookUpdateCenter.selectAddProjectFolders();
  if (!result?.ok) return;
  addProjectFolders = result;
  invalidateAddProjectAudit();
  $('#addProjectProgressArea')?.classList.add('hidden');
  renderAddProjectSelection();
}

async function auditAddProject() {
  if (addProjectBusy || !addProjectFile?.filePath || !getAddProjectFolderPaths().length) return;
  const button = $('#addProjectAuditButton');
  addProjectBusy = true;
  addProjectAudit = null;
  renderAddProjectAudit(null);
  $('#addProjectProgressArea')?.classList.remove('hidden');
  setAddProjectProgress();
  updateAddProjectControls();
  try {
    if (button) button.textContent = 'Auditando...';
    addProjectAudit = await window.hookUpdateCenter.auditAddProject({
      projectPath: addProjectFile.filePath,
      folderPaths: getAddProjectFolderPaths()
    });
    renderAddProjectAudit(addProjectAudit);
  } catch (error) {
    showModal({ title: 'Erro na auditoria', message: friendlyError(error, 'Não foi possível analisar o projeto e as pastas.'), type: 'error' });
  } finally {
    addProjectBusy = false;
    if (button) button.textContent = 'Auditar inclusão';
    updateAddProjectControls();
  }
}

async function runAddProject() {
  if (addProjectBusy) return;
  if (!addProjectAudit?.validSongCount) await auditAddProject();
  if (!addProjectAudit?.validSongCount || !addProjectFile?.filePath) return;
  const confirmed = await confirmModal({
    title: 'Adicionar músicas ao projeto',
    message: `${addProjectAudit.validSongCount} música(s) e ${addProjectAudit.totalIncludedFiles} item(ns) serão adicionados. ${addProjectAudit.reusedTrackCount} pista(s) serão reutilizadas e ${addProjectAudit.newTrackCount} serão criadas. Feche este projeto no REAPER antes de continuar.`,
    type: 'info',
    okText: 'Adicionar músicas',
    cancelText: 'Voltar'
  });
  if (!confirmed) return;

  const button = $('#addProjectRunButton');
  addProjectBusy = true;
  $('#addProjectProgressArea')?.classList.remove('hidden');
  setAddProjectProgress();
  updateAddProjectControls();
  try {
    if (button) button.textContent = 'Adicionando...';
    const result = await window.hookUpdateCenter.runAddProject({
      projectPath: addProjectFile.filePath,
      folderPaths: getAddProjectFolderPaths()
    });
    resetAddProjectState({ clearProject: true });
    const shouldOpen = await confirmModal({
      title: 'Projeto atualizado com sucesso',
      message: `${result.regionCount} música(s) foram adicionadas com ${result.itemCount} item(ns). ${result.reusedTrackCount} pista(s) foram reutilizadas e ${result.newTrackCount} criadas.`,
      type: 'success',
      okText: 'Abrir no REAPER',
      cancelText: 'Agora não'
    });
    addProjectAudit = null;
    renderAddProjectAudit(null);
    if (shouldOpen) await window.hookUpdateCenter.openAddProject({ filePath: result.projectPath });
  } catch (error) {
    showModal({ title: 'Erro no Add Project', message: friendlyError(error, 'Não foi possível adicionar as músicas ao projeto.'), type: 'error' });
  } finally {
    addProjectBusy = false;
    if (button) button.textContent = 'Adicionar ao projeto';
    updateAddProjectControls();
  }
}

function resetAddProjectState({ clearProject = false } = {}) {
  if (clearProject) addProjectFile = null;
  addProjectFolders = null;
  addProjectAudit = null;
  $('#addProjectProgressArea')?.classList.add('hidden');
  setAddProjectProgress();
  renderAddProjectSelection();
  renderAddProjectAudit(null);
}

function clearAddProjectAll() {
  if (addProjectBusy) return;
  resetAddProjectState({ clearProject: true });
}

function clearAddProjectFolders() {
  if (addProjectBusy) return;
  resetAddProjectState();
}

function setupAddProject() {
  $('#addProjectSelectProjectButton')?.addEventListener('click', async () => {
    try { await selectAddProjectFile(); } catch (error) { showModal({ title: 'Add Project', message: friendlyError(error, 'Não foi possível escolher o projeto.'), type: 'error' }); }
  });
  $('#addProjectSelectFoldersButton')?.addEventListener('click', async () => {
    try { await selectAddProjectFolders(); } catch (error) { showModal({ title: 'Add Project', message: friendlyError(error, 'Não foi possível escolher as pastas.'), type: 'error' }); }
  });
  $('#addProjectClearProjectButton')?.addEventListener('click', clearAddProjectAll);
  $('#addProjectAuditButton')?.addEventListener('click', auditAddProject);
  $('#addProjectRunButton')?.addEventListener('click', runAddProject);
  $('#addProjectClearButton')?.addEventListener('click', clearAddProjectFolders);
  window.hookUpdateCenter.onAddProjectProgress?.((progress) => {
    $('#addProjectProgressArea')?.classList.remove('hidden');
    setAddProjectProgress(progress || {});
  });
  renderAddProjectSelection();
  renderAddProjectAudit(null);
}

let directCableState = null;

const directCableUiChannels = {
  projectSync: {
    label: 'Project Sync',
    select: '#directCableProjectSyncAdapterSelect',
    details: '#directCableProjectSyncDetails',
    badge: '#directCableProjectSyncBadge',
    configure: '#directCableProjectSyncConfigureButton',
    restart: '#directCableProjectSyncRestartButton',
    disconnect: '#directCableProjectSyncDisconnectButton',
    result: '#directCableProjectSyncResult'
  },
  timecode: {
    label: 'Time Code principal',
    select: '#directCableTimecodeAdapterSelect',
    details: '#directCableTimecodeDetails',
    badge: '#directCableTimecodeBadge',
    configure: '#directCableTimecodeConfigureButton',
    restart: '#directCableTimecodeRestartButton',
    disconnect: '#directCableTimecodeDisconnectButton',
    result: '#directCableTimecodeResult'
  },
  timecodeBackup: {
    label: 'Time Code reserva',
    select: '#directCableTimecodeBackupAdapterSelect',
    details: '#directCableTimecodeBackupDetails',
    badge: '#directCableTimecodeBackupBadge',
    configure: '#directCableTimecodeBackupConfigureButton',
    restart: '#directCableTimecodeBackupRestartButton',
    disconnect: '#directCableTimecodeBackupDisconnectButton',
    result: '#directCableTimecodeBackupResult'
  }
};

function renderDirectCableChannel(channel, state = directCableState) {
  const ui = directCableUiChannels[channel];
  const select = $(ui.select);
  const details = $(ui.details);
  const badge = $(ui.badge);
  if (!select) return;
  const previous = select.value;
  const adapters = Array.isArray(state?.adapters) ? state.adapters : [];
  const configured = state?.channels?.[channel] || {};
  const otherChannels = Object.keys(directCableUiChannels)
    .filter((candidate) => candidate !== channel);
  const adapterOtherChannel = (adapter) => {
    if (!adapter) return '';
    return otherChannels.find((candidate) => {
      const other = state?.channels?.[candidate] || {};
      return adapter.id === other.detectedAdapterId ||
        (Array.isArray(other.candidateAdapterIds) &&
          other.candidateAdapterIds.includes(adapter.id)) ||
        (!other.detectedAdapterId && adapter.id === other.adapterId);
    }) || '';
  };
  const configuredAdapter = adapters.find((item) =>
    item.id === configured.detectedAdapterId) ||
    (!configured.detectedAdapterId && !configured.adapterAmbiguous
      ? adapters.find((item) => item.id === configured.adapterId) : null);
  select.innerHTML = adapters.length
    ? adapters.map((adapter) => {
      const owner = adapterOtherChannel(adapter);
      const ownerLabel = owner ? directCableUiChannels[owner].label : '';
      return `<option value="${escapeHtml(adapter.id)}">${escapeHtml(adapter.name)}${adapter.description && adapter.description !== adapter.name ? ` — ${escapeHtml(adapter.description)}` : ''}${ownerLabel ? ` — em uso no ${escapeHtml(ownerLabel)}` : ''}</option>`;
    }).join('')
    : '<option value="">Nenhum adaptador Ethernet encontrado</option>';
  const wanted = adapters.some((item) => item.id === previous)
    ? previous
    : (configuredAdapter?.id || adapters[0]?.id || '');
  select.value = wanted;
  const adapter = adapters.find((item) => item.id === wanted);
  const selectedOtherChannel = adapterOtherChannel(adapter);
  const selectedBelongsToOtherChannel = !!selectedOtherChannel;
  const otherLabel = selectedOtherChannel
    ? directCableUiChannels[selectedOtherChannel].label : '';
  const hasConfiguration = !!configured.ip;
  const addressReady = !!configuredAdapter &&
    configuredAdapter.ipv4 === configured.ip;
  const linkReady = addressReady && configuredAdapter.connected;
  if (hasConfiguration && !configuredAdapter) {
    badge.textContent = configured.adapterAmbiguous
      ? 'Escolha a placa correta' : 'Adaptador desconectado';
    badge.classList.remove('direct-cable-badge-online');
    details.textContent = configured.adapterAmbiguous
      ? 'Dois adaptadores possuem a mesma identificação de fábrica. Selecione abaixo qual deles será usado neste canal.'
      : `${configured.adapterName || configured.adapterId || 'A placa configurada'} foi removida do computador.`;
  } else if (hasConfiguration && configuredAdapter) {
    badge.textContent = linkReady
      ? 'Conectada'
      : (configuredAdapter.connected ? 'Reinicie a conexão' : 'Cabo desconectado');
    badge.classList.toggle('direct-cable-badge-online', linkReady);
    details.textContent = configuredAdapter.connected
      ? `${addressReady ? 'Cabo conectado' : 'Configuração da placa precisa ser renovada'}${configuredAdapter.linkSpeed ? ` • ${configuredAdapter.linkSpeed}` : ''}`
      : 'O adaptador está conectado ao computador, mas o cabo de rede foi desconectado.';
  } else if (adapter) {
    badge.textContent = adapter.connected ? 'Disponível' : 'Aguardando cabo';
    badge.classList.remove('direct-cable-badge-online');
    details.textContent = `${adapter.connected ? 'Cabo conectado' : 'Sem sinal do cabo'}${adapter.linkSpeed ? ` • ${adapter.linkSpeed}` : ''}`;
  } else {
    badge.textContent = state?.supported === false ? 'Indisponível' : 'Não detectado';
    badge.classList.remove('direct-cable-badge-online');
    details.textContent = state?.error || 'Conecte um adaptador USB–Ethernet e clique em detectar novamente.';
  }
  const configureButton = $(ui.configure);
  configureButton.textContent = hasConfiguration
    ? (configuredAdapter ? 'Conectada' : 'Conectar nova placa')
    : 'Conectar';
  configureButton.disabled = !adapter || selectedBelongsToOtherChannel ||
    (hasConfiguration && !!configuredAdapter);
  $(ui.restart).disabled = !hasConfiguration;
  $(ui.disconnect).disabled = !hasConfiguration;
  const result = $(ui.result);
  if (result) {
    result.classList.toggle('is-success', linkReady);
    result.classList.toggle('is-error', hasConfiguration && !linkReady);
    result.textContent = selectedBelongsToOtherChannel && !configuredAdapter
      ? `Esta placa já está sendo usada no ${otherLabel}. Conecte outro adaptador para o ${ui.label}.`
      : (linkReady
      ? `${ui.label} conectado. Se o cabo ou adaptador for retirado, a conexão voltará automaticamente ao reconectar.`
      : (hasConfiguration
          ? (configuredAdapter
              ? 'Conexão interrompida. Aguardando o cabo voltar; use Reiniciar conexão se necessário.'
              : (configured.adapterAmbiguous
                  ? 'Escolha a placa correta e clique em Conectar nova placa. A Hook Center gravará o GUID exclusivo dela.'
                  : 'O adaptador configurado foi desconectado. Reconecte-o ou escolha outra placa e clique em Conectar nova placa.'))
          : `Escolha a placa dedicada ao ${ui.label} e clique em Conectar.`));
  }
}

function renderDirectCableState(state = directCableState) {
  renderDirectCableChannel('projectSync', state);
  renderDirectCableChannel('timecode', state);
  renderDirectCableChannel('timecodeBackup', state);
}

async function refreshDirectCableState() {
  for (const ui of Object.values(directCableUiChannels)) {
    if ($(ui.result)) $(ui.result).textContent = 'Detectando adaptadores Ethernet...';
  }
  try {
    directCableState = await window.hookUpdateCenter.getDirectCableState();
    renderDirectCableState(directCableState);
  } catch (error) {
    directCableState = { ok: false, adapters: [], error: friendlyError(error) };
    renderDirectCableState(directCableState);
  }
}

async function configureDirectCableFromUi(channel) {
  const ui = directCableUiChannels[channel];
  const adapterId = $(ui.select)?.value || '';
  if (!adapterId) {
    showModal({ title: ui.label, message: `Escolha a placa dedicada ao ${ui.label}.`, type: 'error' });
    return;
  }
  const confirmed = await confirmModal({
    title: `Conectar Placa ${ui.label}?`,
    message: `A Hook Center configurará esta placa para conectar o ${ui.label}. O sistema poderá pedir a senha de administrador. O Wi‑Fi e os demais adaptadores não serão alterados.`,
    type: 'info',
    okText: 'Conectar'
  });
  if (!confirmed) return;
  const button = $(ui.configure);
  const resultBox = $(ui.result);
  button.disabled = true;
  if (resultBox) resultBox.textContent = 'Aguardando autorização do sistema...';
  try {
    const result = await window.hookUpdateCenter.configureDirectCable({ channel, adapterId });
    directCableState = result.state;
    renderDirectCableState(directCableState);
    if (resultBox) resultBox.textContent = `${ui.label} conectado em ${result.ip}.`;
    const peer = channel === 'projectSync' ? 'PC B' : 'PC C';
    showModal({ title: `Placa ${ui.label} conectada`, message: `A placa do ${ui.label} foi conectada usando ${result.ip}. Faça a mesma conexão na placa correspondente do ${peer}.`, type: 'success' });
  } catch (error) {
    if (resultBox) resultBox.textContent = friendlyError(error, `Não foi possível conectar a placa ${ui.label}.`);
    showModal({ title: `Placa ${ui.label}`, message: friendlyError(error, `Não foi possível conectar a placa ${ui.label}.`), type: 'error' });
  } finally {
    button.disabled = false;
  }
}

async function disconnectDirectCableFromUi(channel) {
  const ui = directCableUiChannels[channel];
  const configured = directCableState?.channels?.[channel] || {};
  const adapterId = configured.adapterId || $(ui.select)?.value || '';
  if (!adapterId) return;
  const confirmed = await confirmModal({
    title: `Desconectar Placa ${ui.label}?`,
    message: `A Hook Center deixará de usar esta placa para o ${ui.label}. O Wi-Fi e os demais adaptadores não serão alterados.`,
    type: 'info',
    okText: 'Desconectar'
  });
  if (!confirmed) return;
  const button = $(ui.disconnect);
  const resultBox = $(ui.result);
  button.disabled = true;
  try {
    const result = await window.hookUpdateCenter.disconnectDirectCable({ channel, adapterId });
    directCableState = result.state;
    renderDirectCableState(directCableState);
    if (resultBox) {
      resultBox.textContent = `${ui.label} desconectado.`;
    }
  } catch (error) {
    showModal({ title: `Placa ${ui.label}`, message: friendlyError(error, 'Não foi possível desconectar a placa.'), type: 'error' });
  } finally {
    button.disabled = false;
  }
}

async function restartDirectCableFromUi(channel) {
  const ui = directCableUiChannels[channel];
  const button = $(ui.restart);
  const resultBox = $(ui.result);
  button.disabled = true;
  if (resultBox) resultBox.textContent = `Reiniciando a conexão ${ui.label}...`;
  try {
    const result = await window.hookUpdateCenter.restartDirectCable({ channel });
    directCableState = result.state;
    renderDirectCableState(directCableState);
    if (resultBox) {
      resultBox.textContent = result.connected
        ? `${ui.label} reconectado.`
        : `${ui.label} reiniciado e aguardando o cabo ou o outro computador.`;
    }
  } catch (error) {
    const message = friendlyError(error, `Não foi possível reiniciar a conexão ${ui.label}.`);
    if (resultBox) resultBox.textContent = message;
    showModal({ title: `Placa ${ui.label}`, message, type: 'error' });
  } finally {
    button.disabled = false;
  }
}

const pingPongGame = {
  running: false,
  frame: 0,
  lastFrameAt: 0,
  width: 960,
  height: 540,
  paddleWidth: 18,
  paddleHeight: 112,
  leftY: 214,
  rightY: 214,
  ballX: 480,
  ballY: 270,
  ballRadius: 11,
  ballVx: 390,
  ballVy: 130,
  leftScore: 0,
  rightScore: 0,
  speedMultiplier: 1,
  serveResumeAt: 0,
  keys: new Set()
};

function updatePingPongHeader() {
  const toggle = $('#pingPongToggleButton');
  const overlay = $('#pingPongStartOverlay');
  const score = $('#pingPongScore');
  const status = $('#pingPongStatus');
  if (toggle) {
    toggle.textContent = pingPongGame.running ? 'Encerrar' : 'Iniciar';
    toggle.classList.toggle('pingpong-stop-button', pingPongGame.running);
  }
  overlay?.classList.toggle('hidden', pingPongGame.running);
  if (score) score.innerHTML = `${pingPongGame.leftScore}&nbsp;&nbsp;×&nbsp;&nbsp;${pingPongGame.rightScore}`;
  if (status) status.textContent = pingPongGame.running
    ? `Partida em andamento • ${pingPongGame.speedMultiplier}x`
    : `Pronto para jogar • ${pingPongGame.speedMultiplier}x`;
}

function resetPingPongBall(direction = (Math.random() < 0.5 ? -1 : 1)) {
  pingPongGame.ballX = pingPongGame.width / 2;
  pingPongGame.ballY = pingPongGame.height / 2;
  pingPongGame.ballVx = 390 * direction;
  pingPongGame.ballVy = (100 + Math.random() * 150) * (Math.random() < 0.5 ? -1 : 1);
}

function drawPingPongGame() {
  const canvas = $('#pingPongCanvas');
  const ctx = canvas?.getContext('2d');
  if (!ctx) return;
  const { width, height, paddleWidth, paddleHeight, leftY, rightY, ballX, ballY, ballRadius } = pingPongGame;

  const background = ctx.createLinearGradient(0, 0, width, height);
  background.addColorStop(0, '#080910');
  background.addColorStop(0.5, '#151023');
  background.addColorStop(1, '#080910');
  ctx.fillStyle = background;
  ctx.fillRect(0, 0, width, height);

  ctx.strokeStyle = 'rgba(255, 255, 255, .18)';
  ctx.lineWidth = 4;
  ctx.setLineDash([14, 18]);
  ctx.beginPath();
  ctx.moveTo(width / 2, 22);
  ctx.lineTo(width / 2, height - 22);
  ctx.stroke();
  ctx.setLineDash([]);

  ctx.shadowBlur = 22;
  ctx.shadowColor = '#9eff00';
  ctx.fillStyle = '#9eff00';
  ctx.fillRect(34, leftY, paddleWidth, paddleHeight);
  ctx.shadowColor = '#bb39ff';
  ctx.fillStyle = '#bb39ff';
  ctx.fillRect(width - 34 - paddleWidth, rightY, paddleWidth, paddleHeight);

  ctx.shadowColor = '#ffffff';
  ctx.shadowBlur = 18;
  ctx.fillStyle = '#ffffff';
  ctx.beginPath();
  ctx.arc(ballX, ballY, ballRadius, 0, Math.PI * 2);
  ctx.fill();
  ctx.shadowBlur = 0;
}

function updatePingPongGame(deltaSeconds) {
  const game = pingPongGame;
  const paddleSpeed = 470;
  if (game.keys.has('KeyW')) game.leftY -= paddleSpeed * deltaSeconds;
  if (game.keys.has('KeyS')) game.leftY += paddleSpeed * deltaSeconds;
  if (game.keys.has('ArrowUp')) game.rightY -= paddleSpeed * deltaSeconds;
  if (game.keys.has('ArrowDown')) game.rightY += paddleSpeed * deltaSeconds;
  game.leftY = Math.max(0, Math.min(game.height - game.paddleHeight, game.leftY));
  game.rightY = Math.max(0, Math.min(game.height - game.paddleHeight, game.rightY));

  // Depois de cada ponto, a bola permanece visível e parada no centro por
  // meio segundo. A pausa usa tempo real e não é encurtada pelo modo 2x–5x.
  if (game.serveResumeAt > performance.now()) return;
  game.serveResumeAt = 0;

  game.ballX += game.ballVx * deltaSeconds;
  game.ballY += game.ballVy * deltaSeconds;
  if (game.ballY - game.ballRadius <= 0 && game.ballVy < 0) game.ballVy *= -1;
  if (game.ballY + game.ballRadius >= game.height && game.ballVy > 0) game.ballVy *= -1;

  const leftPaddleX = 34 + game.paddleWidth;
  const rightPaddleX = game.width - 34 - game.paddleWidth;
  const bounceFromPaddle = (paddleY, direction) => {
    const relative = (game.ballY - (paddleY + game.paddleHeight / 2)) / (game.paddleHeight / 2);
    const speed = Math.min(720, Math.hypot(game.ballVx, game.ballVy) * 1.045);
    game.ballVx = Math.cos(relative * 0.78) * speed * direction;
    game.ballVy = Math.sin(relative * 0.78) * speed;
  };

  if (game.ballVx < 0 && game.ballX - game.ballRadius <= leftPaddleX && game.ballX > 25 && game.ballY >= game.leftY && game.ballY <= game.leftY + game.paddleHeight) {
    game.ballX = leftPaddleX + game.ballRadius;
    bounceFromPaddle(game.leftY, 1);
  }
  if (game.ballVx > 0 && game.ballX + game.ballRadius >= rightPaddleX && game.ballX < game.width - 25 && game.ballY >= game.rightY && game.ballY <= game.rightY + game.paddleHeight) {
    game.ballX = rightPaddleX - game.ballRadius;
    bounceFromPaddle(game.rightY, -1);
  }

  if (game.ballX < -game.ballRadius) {
    game.rightScore += 1;
    resetPingPongBall(1);
    game.serveResumeAt = performance.now() + 500;
    updatePingPongHeader();
  } else if (game.ballX > game.width + game.ballRadius) {
    game.leftScore += 1;
    resetPingPongBall(-1);
    game.serveResumeAt = performance.now() + 500;
    updatePingPongHeader();
  }
}

function runPingPongFrame(now) {
  if (!pingPongGame.running) return;
  const delta = Math.min(0.032, Math.max(0, (now - pingPongGame.lastFrameAt) / 1000));
  pingPongGame.lastFrameAt = now;
  const acceleratedDelta = delta * pingPongGame.speedMultiplier;
  const steps = Math.max(1, Math.ceil(acceleratedDelta / 0.008));
  const stepDelta = acceleratedDelta / steps;
  for (let step = 0; step < steps; step += 1) updatePingPongGame(stepDelta);
  drawPingPongGame();
  pingPongGame.frame = requestAnimationFrame(runPingPongFrame);
}

function startPingPongGame() {
  if (pingPongGame.running) return;
  pingPongGame.running = true;
  pingPongGame.leftScore = 0;
  pingPongGame.rightScore = 0;
  pingPongGame.leftY = (pingPongGame.height - pingPongGame.paddleHeight) / 2;
  pingPongGame.rightY = pingPongGame.leftY;
  pingPongGame.keys.clear();
  pingPongGame.serveResumeAt = 0;
  resetPingPongBall();
  pingPongGame.lastFrameAt = performance.now();
  updatePingPongHeader();
  $('#pingPongCanvas')?.focus();
  pingPongGame.frame = requestAnimationFrame(runPingPongFrame);
}

function stopPingPongGame() {
  pingPongGame.running = false;
  pingPongGame.keys.clear();
  pingPongGame.serveResumeAt = 0;
  if (pingPongGame.frame) cancelAnimationFrame(pingPongGame.frame);
  pingPongGame.frame = 0;
  updatePingPongHeader();
  drawPingPongGame();
}

function togglePingPongGame() {
  if (pingPongGame.running) stopPingPongGame();
  else startPingPongGame();
}

function resizePingPongCanvas() {
  const canvas = $('#pingPongCanvas');
  const shell = canvas?.parentElement;
  if (!canvas || !shell) return;
  const availableWidth = shell.clientWidth;
  const availableHeight = shell.clientHeight;
  if (availableWidth <= 0 || availableHeight <= 0) return;
  const scale = Math.min(availableWidth / pingPongGame.width, availableHeight / pingPongGame.height);
  canvas.style.width = `${Math.max(1, Math.floor(pingPongGame.width * scale))}px`;
  canvas.style.height = `${Math.max(1, Math.floor(pingPongGame.height * scale))}px`;
}

function setupPingPongGame() {
  const canvas = $('#pingPongCanvas');
  $('#pingPongToggleButton')?.addEventListener('click', togglePingPongGame);
  $('#pingPongStartButton')?.addEventListener('click', startPingPongGame);
  $('#pingPongSpeedSelect')?.addEventListener('change', (event) => {
    pingPongGame.speedMultiplier = Math.max(1, Math.min(5,
      Math.round(Number(event.currentTarget.value) || 1)));
    event.currentTarget.value = String(pingPongGame.speedMultiplier);
    updatePingPongHeader();
  });
  document.addEventListener('keydown', (event) => {
    if (!pingPongGame.running || selectedToolsPanel !== 'pingpong') return;
    if (!['KeyW', 'KeyS', 'ArrowUp', 'ArrowDown'].includes(event.code)) return;
    event.preventDefault();
    pingPongGame.keys.add(event.code);
  });
  document.addEventListener('keyup', (event) => pingPongGame.keys.delete(event.code));
  window.addEventListener('blur', () => pingPongGame.keys.clear());
  canvas?.addEventListener('pointermove', (event) => {
    if (!pingPongGame.running || !event.buttons) return;
    const rect = canvas.getBoundingClientRect();
    const x = (event.clientX - rect.left) * (pingPongGame.width / rect.width);
    const y = (event.clientY - rect.top) * (pingPongGame.height / rect.height) - pingPongGame.paddleHeight / 2;
    if (x < pingPongGame.width / 2) pingPongGame.leftY = Math.max(0, Math.min(pingPongGame.height - pingPongGame.paddleHeight, y));
    else pingPongGame.rightY = Math.max(0, Math.min(pingPongGame.height - pingPongGame.paddleHeight, y));
  });
  const stage = canvas?.parentElement;
  if (stage && typeof ResizeObserver === 'function') {
    pingPongResizeObserver = new ResizeObserver(resizePingPongCanvas);
    pingPongResizeObserver.observe(stage);
  }
  updatePingPongHeader();
  drawPingPongGame();
}

function updateHookMidiNamePreview() {
  const input = $('#hookMidiPortName');
  const rootName = String(input?.value || 'Hook MIDI').replace(/\s+/g, ' ').trim().slice(0, 27) || 'Hook MIDI';
  if ($('#hookMidiNamePreviewA')) $('#hookMidiNamePreviewA').textContent = `${rootName} (A)`;
  if ($('#hookMidiNamePreviewB')) $('#hookMidiNamePreviewB').textContent = `${rootName} (B)`;
}

function renderHookMidiAvailability(nextState = hookMidiState) {
  const data = nextState || {};
  hookMidiState = data;
  const badge = $('#hookMidiAvailabilityBadge');
  const runtimeBadge = $('#hookMidiRuntimeBadge');
  const message = $('#hookMidiSystemMessage');
  const startButton = $('#hookMidiStartButton');
  const refreshButton = $('#hookMidiRefreshButton');
  const installButton = $('#hookMidiInstallButton');
  const nameInput = $('#hookMidiPortName');
  const nameField = document.querySelector('.hook-midi-name-field');
  const windows10Card = $('#hookMidiWindows10Card');
  const macCard = $('#hookMidiMacCard');
  const portsCard = $('#hookMidiPortsCard');
  const portsList = $('#hookMidiPortsList');
  const countBadge = $('#hookMidiPortCountBadge');
  const mtcOutputInput = $('#hookMidiMtcOutputName');
  const mtcOutputOptions = $('#hookMidiMtcOutputOptions');
  const mtcBadge = $('#hookMidiMtcBadge');
  const grandMa2Card = $('#hookMidiGrandMa2Card');
  const ports = Array.isArray(data.ports) ? data.ports : [];
  const busy = hookMidiBusy || data.busy === true;
  const macos = HOOK_CENTER_IS_MACOS || data.macos === true || data.platform === 'darwin';
  const heroDescription = $('#hookMidiHeroDescription');
  const platformLabel = $('#hookMidiPlatformLabel');
  const providerTitle = $('#hookMidiProviderTitle');
  windows10Card?.classList.toggle('hidden', data.windows10 !== true);
  macCard?.classList.toggle('hidden', !macos);
  grandMa2Card?.classList.toggle('hidden', macos);
  portsCard?.classList.toggle('hidden', data.supported !== true || macos);
  nameField?.classList.toggle('hidden', macos);
  installButton?.classList.toggle('hidden', !(data.supported && !data.consoleInstalled));
  if (macos) {
    if (heroDescription) heroDescription.textContent = 'Use o CoreMIDI e o Driver IAC nativos do macOS para comunicar o VS Hook, o REAPER e outros programas.';
    if (platformLabel) platformLabel.textContent = 'macOS';
    if (providerTitle) providerTitle.textContent = 'CoreMIDI — Driver IAC';
    if (badge) badge.textContent = 'Nativo do macOS';
    if (runtimeBadge) runtimeBadge.textContent = 'Sem instalação';
    if (message) message.textContent = 'Abra o Estúdio MIDI (Command+2), ative o Driver IAC e crie um barramento chamado Hook MIDI.';
    if (startButton) startButton.textContent = 'Abrir Estúdio MIDI';
  } else if (data.supported && data.consoleInstalled) {
    if (heroDescription) heroDescription.textContent = 'Crie portas MIDI virtuais para comunicar o VS Hook, o REAPER e outros programas no Windows 11.';
    if (platformLabel) platformLabel.textContent = 'Windows 11';
    if (providerTitle) providerTitle.textContent = 'Windows MIDI Services';
    if (badge) badge.textContent = 'Windows 11 compatível';
    if (runtimeBadge) runtimeBadge.textContent = data.serviceRunning ? 'Serviço ativo' : 'Pronto para iniciar';
    if (message) message.textContent = data.serviceRunning
      ? 'Windows MIDI Services ativo. Crie um par virtual para conectar dois programas neste computador.'
      : 'Componentes oficiais instalados. O serviço MIDI será iniciado pelo Windows ao criar as portas.';
    if (startButton) startButton.textContent = busy ? 'Criando...' : 'Criar portas';
  } else if (data.supported) {
    if (platformLabel) platformLabel.textContent = 'Windows 11';
    if (providerTitle) providerTitle.textContent = 'Windows MIDI Services';
    if (badge) badge.textContent = 'Windows 11';
    if (runtimeBadge) runtimeBadge.textContent = 'Componentes ausentes';
    if (message) message.textContent = 'Instale o Windows MIDI Services Runtime & Tools oficial para a Hook Center criar e remover as portas virtuais.';
    if (startButton) startButton.textContent = 'Instalação necessária';
  } else if (data.windows10) {
    if (platformLabel) platformLabel.textContent = 'Windows 10';
    if (providerTitle) providerTitle.textContent = 'Portas MIDI virtuais';
    if (badge) badge.textContent = 'Windows 10';
    if (runtimeBadge) runtimeBadge.textContent = 'Não compatível';
    if (message) message.textContent = 'O Hook MIDI requer o Windows 11. Para criar portas MIDI virtuais neste computador, recomendamos o loopMIDI.';
    if (startButton) startButton.textContent = 'Requer Windows 11';
  } else {
    if (badge) badge.textContent = 'Somente Windows 11';
    if (runtimeBadge) runtimeBadge.textContent = 'Indisponível';
    if (message) message.textContent = 'O Hook MIDI está disponível exclusivamente para computadores com Windows 11.';
    if (startButton) startButton.textContent = 'Indisponível neste sistema';
  }
  if (startButton) startButton.disabled = busy || !data.supported || (!macos && !data.consoleInstalled);
  if (refreshButton) refreshButton.disabled = busy;
  if (installButton) installButton.disabled = busy;
  if (nameInput) nameInput.disabled = macos || busy || !data.supported || !data.consoleInstalled;
  if (countBadge) countBadge.textContent = `${ports.length} ${ports.length === 1 ? 'par' : 'pares'}`;
  if (portsList) {
    portsList.innerHTML = ports.length
      ? ports.map((port) => `
        <div class="hook-midi-port-item">
          <div class="hook-midi-port-names">
            <strong>${escapeHtml(port.endpointA || `${port.rootName} (A)`)}</strong>
            <span>↔ ${escapeHtml(port.endpointB || `${port.rootName} (B)`)}</span>
          </div>
          <button class="secondary-button hook-midi-remove-button" type="button" data-hook-midi-remove="${escapeHtml(port.associationId)}" ${busy ? 'disabled' : ''}>Remover</button>
        </div>`).join('')
      : '<p class="muted">Nenhuma porta criada pela Hook Center nesta sessão do Windows.</p>';
  }
  if (mtcOutputOptions) {
    mtcOutputOptions.innerHTML = ports.map((port) =>
      `<option value="${escapeHtml(port.endpointA || `${port.rootName} (A)`)}"></option>`).join('');
  }
  if (mtcOutputInput && document.activeElement !== mtcOutputInput) {
    mtcOutputInput.value = String(data.mtcOutputName ||
      (macos ? 'Hook MIDI' : 'Hook MIDI (A)'));
  }
  if (mtcBadge) {
    const activeSource = String(data.mtcSwitch?.activeSource || '');
    mtcBadge.textContent = activeSource
      ? `MTC ativo: ${activeSource}`
      : data.mtcOutputName
        ? `Saída: ${data.mtcOutputName}` : 'Escolha a saída';
  }
  if (!macos) renderHookMidiMtcSwitch(data.mtcSwitch || {});
  updateHookMidiNamePreview();
}

function renderHookMidiMtcSwitch(state = {}) {
  const active = $('#hookMidiMtcActiveSource');
  const status = $('#hookMidiMtcSourcesStatus');
  const autoButton = $('#hookMidiMtcAutoButton');
  const backupButton = $('#hookMidiMtcBackupButton');
  const primaryButton = $('#hookMidiMtcPrimaryButton');
  const activeSource = String(state.activeSource || '');
  const manualRole = String(state.manualRole || '');
  if (active) {
    active.textContent = activeSource
      ? `Fonte entregue ao grandMA2: ${activeSource}`
      : 'Aguardando PC A e PC B';
  }
  if (status) {
    status.textContent = `PC A: ${state.primary?.connected ? 'conectado' : 'desconectado'} · ` +
      `PC B: ${state.backup?.connected ? 'conectado' : 'desconectado'}`;
  }
  autoButton?.classList.toggle('active', !manualRole);
  backupButton?.classList.toggle('active', manualRole === 'b');
  primaryButton?.classList.toggle('active', manualRole === 'a');
}

async function setHookMidiMtcSwitchSource(source) {
  try {
    const state = await window.hookUpdateCenter.setHookMidiMtcSwitchSource({ source });
    hookMidiState = { ...(hookMidiState || {}), mtcSwitch: state };
    renderHookMidiAvailability();
  } catch (error) {
    showModal({
      title: 'Switch MTC',
      message: hookMidiErrorMessage(error,
        'Não foi possível alterar a fonte MTC.'),
      type: 'error'
    });
  }
}

async function saveHookMidiMtcOutputFromUi() {
  const button = $('#hookMidiMtcSaveButton');
  const name = String($('#hookMidiMtcOutputName')?.value || '').trim();
  if (!name || hookMidiBusy) return;
  hookMidiBusy = true;
  if (button) {
    button.disabled = true;
    button.textContent = 'Configurando...';
  }
  try {
    const result = await window.hookUpdateCenter.setHookMidiMtcOutput({ name });
    hookMidiState = result?.state || hookMidiState;
    renderHookMidiAvailability();
    showModal({
      title: 'Saída MTC configurada',
      message: `O VS Hook usará ${result.name}. A porta precisa permanecer ativa durante o show.`,
      type: 'success'
    });
  } catch (error) {
    showModal({
      title: 'Não foi possível configurar o MTC',
      message: hookMidiErrorMessage(error,
        'Abra o REAPER, crie a porta MIDI e tente novamente.'),
      type: 'error'
    });
  } finally {
    hookMidiBusy = false;
    if (button) {
      button.disabled = false;
      button.textContent = 'Usar esta saída MTC';
    }
  }
}

function hookMidiErrorMessage(error, fallback) {
  const raw = String(error?.message || error || '').replace(/^Error invoking remote method '[^']+':\s*/i, '').replace(/^Error:\s*/i, '').trim();
  return raw || fallback;
}

function renderMacShowMode(nextState = macShowModeState) {
  const data = nextState || {};
  macShowModeState = data;
  const badge = $('#macShowModeBadge');
  const title = $('#macShowModeTitle');
  const description = $('#macShowModeDescription');
  const toggle = $('#macShowModeToggleButton');
  const refresh = $('#macShowModeRefreshButton');
  const platform = data.platform || window.hookUpdateCenter?.platform;
  const macos = platform === 'darwin';
  const windows = platform === 'win32';
  const supported = (macos || windows) && data.supported !== false;
  const enabled = data.enabled === true;

  if (!supported) {
    if (badge) badge.textContent = 'Indisponível';
    if (title) title.textContent = 'Indisponível neste sistema';
    if (description) description.textContent = 'O Modo Show está disponível no Windows e no macOS.';
  } else if (data.ok === false) {
    if (badge) badge.textContent = 'Não foi possível consultar';
    if (title) title.textContent = 'Estado não confirmado';
    if (description) description.textContent = data.error || 'Não foi possível consultar a configuração de energia do macOS.';
  } else if (enabled) {
    if (badge) badge.textContent = 'Modo Show ativo';
    if (title) title.textContent = macos ? 'Tampa fechada liberada' : 'Repouso por inatividade bloqueado';
    if (description) description.textContent = macos
      ? 'O Mac continuará ativo ao fechar a tampa, mesmo sem monitor externo. Desative ao terminar o show.'
      : 'O Windows não entrará em repouso e fechar a tampa não fará nada, tanto na tomada quanto na bateria. Desative ao terminar o show.';
  } else {
    if (badge) badge.textContent = 'Modo Show desligado';
    if (title) title.textContent = macos ? 'Tampa fechada suspende o Mac' : 'Repouso normal habilitado';
    if (description) description.textContent = macos
      ? 'Ative antes do show para manter o REAPER e o áudio funcionando com a tampa fechada.'
      : 'Ative antes do show para impedir que o Windows suspenda o REAPER por inatividade.';
  }
  if (toggle) {
    toggle.textContent = enabled ? 'Desativar Modo Show' : 'Ativar Modo Show';
    toggle.disabled = macShowModeBusy || !supported;
  }
  if (refresh) refresh.disabled = macShowModeBusy;
}

async function refreshMacShowMode() {
  if (macShowModeBusy) return;
  try {
    renderMacShowMode(await window.hookUpdateCenter.getMacShowModeState());
  } catch (error) {
    renderMacShowMode({
      ok: false,
      supported: window.hookUpdateCenter?.platform === 'darwin',
      platform: window.hookUpdateCenter?.platform,
      error: friendlyError(error, 'Não foi possível consultar o Modo Show.')
    });
  }
}

async function toggleMacShowMode() {
  if (macShowModeBusy || !['darwin', 'win32'].includes(window.hookUpdateCenter?.platform)) return;
  const enabling = macShowModeState?.enabled !== true;
  if (enabling) {
    const confirmed = await confirmModal({
      title: 'Ativar Modo Show?',
      message: window.hookUpdateCenter?.platform === 'darwin'
        ? 'O Mac continuará ligado e reproduzindo áudio mesmo com a tampa fechada, sem monitor externo. Não o coloque em mochila, case ou local sem ventilação enquanto este modo estiver ativo.'
        : 'O Windows não entrará em repouso por inatividade e fechar a tampa não fará nada, na tomada ou bateria. A Hook Center pedirá autorização do Windows para aplicar essa configuração.',
      type: 'info',
      okText: 'Ativar',
      cancelText: 'Cancelar'
    });
    if (!confirmed) return;
  }
  macShowModeBusy = true;
  renderMacShowMode();
  try {
    const next = await window.hookUpdateCenter.setMacShowMode({ enabled: enabling });
    renderMacShowMode(next);
  } catch (error) {
    showModal({
      title: 'Modo Show',
      message: friendlyError(error, enabling
        ? 'Não foi possível ativar o Modo Show.'
        : 'Não foi possível desativar o Modo Show.'),
      type: 'error'
    });
    await refreshMacShowMode();
  } finally {
    macShowModeBusy = false;
    renderMacShowMode();
  }
}

async function refreshHookMidiState() {
  if (hookMidiBusy) return;
  if (!hookMidiState) renderHookMidiAvailability({
    platform: window.hookUpdateCenter?.platform,
    supported: window.hookUpdateCenter?.platform === 'win32' && Number.parseInt(String(window.hookUpdateCenter?.osRelease || '').split('.')[2] || '0', 10) >= 22000,
    windows10: window.hookUpdateCenter?.platform === 'win32' && Number.parseInt(String(window.hookUpdateCenter?.osRelease || '').split('.')[2] || '0', 10) < 22000,
    ports: []
  });
  try {
    renderHookMidiAvailability(await window.hookUpdateCenter.getHookMidiState());
  } catch (error) {
    showModal({ title: 'Hook MIDI', message: hookMidiErrorMessage(error, 'Não foi possível verificar o Windows MIDI Services.'), type: 'error' });
  }
}

async function createHookMidiPortFromUi() {
  if (hookMidiBusy) return;
  if (hookMidiState?.macos === true || window.hookUpdateCenter?.platform === 'darwin') {
    hookMidiBusy = true;
    renderHookMidiAvailability();
    try {
      await window.hookUpdateCenter.openHookMidiComponents();
    } catch (error) {
      showModal({ title: 'Hook MIDI', message: hookMidiErrorMessage(error, 'Não foi possível abrir a Configuração de Áudio e MIDI.'), type: 'error' });
    } finally {
      hookMidiBusy = false;
      renderHookMidiAvailability();
    }
    return;
  }
  hookMidiBusy = true;
  renderHookMidiAvailability();
  try {
    const result = await window.hookUpdateCenter.createHookMidiPort({ rootName: $('#hookMidiPortName')?.value || 'Hook MIDI' });
    hookMidiState = result?.state || await window.hookUpdateCenter.getHookMidiState();
    showModal({
      title: 'Portas Hook MIDI criadas',
      message: `${result.created.endpointA} e ${result.created.endpointB} já estão disponíveis nos programas MIDI. Envie por uma ponta e receba pela outra.`,
      type: 'success'
    });
  } catch (error) {
    showModal({ title: 'Não foi possível criar', message: hookMidiErrorMessage(error, 'O Windows MIDI Services não conseguiu criar as portas.'), type: 'error' });
  } finally {
    hookMidiBusy = false;
    renderHookMidiAvailability();
  }
}

async function removeHookMidiPortFromUi(associationId) {
  const port = (hookMidiState?.ports || []).find((item) => item.associationId === associationId);
  if (!port || hookMidiBusy) return;
  const confirmed = await confirmModal({
    title: 'Remover portas Hook MIDI?',
    message: `As portas ${port.endpointA} e ${port.endpointB} serão desconectadas dos programas que estiverem usando elas.`,
    type: 'info',
    okText: 'Remover',
    cancelText: 'Cancelar'
  });
  if (!confirmed) return;
  hookMidiBusy = true;
  renderHookMidiAvailability();
  try {
    const result = await window.hookUpdateCenter.removeHookMidiPort({ associationId });
    hookMidiState = result?.state || await window.hookUpdateCenter.getHookMidiState();
  } catch (error) {
    showModal({ title: 'Não foi possível remover', message: hookMidiErrorMessage(error, 'O Windows MIDI Services não conseguiu remover as portas.'), type: 'error' });
  } finally {
    hookMidiBusy = false;
    renderHookMidiAvailability();
  }
}

async function installHookMidiComponentsFromUi() {
  if (hookMidiBusy) return;
  hookMidiBusy = true;
  renderHookMidiAvailability();
  const button = $('#hookMidiInstallButton');
  if (button) button.textContent = 'Abrindo instalador...';
  try {
    const result = await window.hookUpdateCenter.openHookMidiComponents();
    if (result?.alreadyInstalled) {
      hookMidiState = await window.hookUpdateCenter.getHookMidiState();
      return;
    }
    showModal({
      title: result?.external ? 'Windows MIDI Services' : 'Instalador iniciado',
      message: result?.external
        ? 'A página oficial da Microsoft foi aberta. Instale o Windows MIDI Services Runtime & Tools e depois clique em Atualizar.'
        : 'Conclua a instalação oficial da Microsoft. Depois volte à Hook Center e clique em Atualizar para liberar a criação das portas.',
      type: 'info'
    });
  } catch (error) {
    showModal({ title: 'Não foi possível instalar', message: hookMidiErrorMessage(error, 'Não foi possível abrir o instalador do Windows MIDI Services.'), type: 'error' });
  } finally {
    hookMidiBusy = false;
    if (button) button.textContent = 'Instalar componentes oficiais';
    renderHookMidiAvailability();
  }
}

function copyProjectIsBusy(data = copyProjectState) {
  return ['discovering', 'preparing', 'checking', 'sending', 'receiving', 'paused'].includes(
    String(data?.phase || ''));
}

function renderCopyProjectState(nextState = copyProjectState) {
  if (nextState) copyProjectState = nextState;
  const data = copyProjectState || { phase: 'idle' };
  const busy = copyProjectIsBusy(data);
  const waiting = data.phase === 'waiting' && data.receiving === true;
  const receiverActive = data.receiving === true;
  const sourceButton = $('#copyProjectSelectSourceButton');
  const sourceFileButton = $('#copyProjectSelectFileButton');
  const destinationButton = $('#copyProjectSelectDestinationButton');
  const sendButton = $('#copyProjectSendButton');
  const cancelButton = $('#copyProjectCancelButton');
  const openButton = $('#copyProjectOpenDestinationButton');
  const shareButton = $('#copyProjectShareButton');
  const devicesList = $('#copyProjectDevicesList');
  const refreshDevicesButton = $('#copyProjectRefreshDevicesButton');
  const statusBadge = $('#copyProjectStatusBadge');
  const progressBar = $('#copyProjectProgressBar');
  const total = Math.max(0, Number(data.totalBytes) || 0);
  const done = Math.max(0, Math.min(total, Number(data.bytesDone) || 0));
  const percent = total > 0 ? Math.min(100, Math.round((done * 100) / total))
    : data.phase === 'completed' ? 100 : 0;
  const phaseLabels = {
    idle: 'Parado', waiting: 'Aguardando emissor', sharing: 'Disponível na rede', discovering: 'Procurando receptor',
    preparing: 'Preparando arquivos', checking: 'Preparando destino',
    sending: 'Enviando', receiving: 'Recebendo', paused: 'Pausado',
    completed: 'Concluído', error: 'Erro'
  };
  const titleLabels = {
    idle: 'Aguardando', waiting: 'Pronto para receber', sharing: 'Pronto para o celular', discovering: 'Localizando o outro PC',
    preparing: 'Preparando a pasta', checking: 'Preparando o destino',
    sending: 'Enviando arquivos', receiving: 'Recebendo arquivos', paused: 'Aguardando reconexão',
    completed: 'Transferência concluída', error: 'Falha na transferência'
  };

  if ($('#copyProjectSourceName')) {
    $('#copyProjectSourceName').textContent = copyProjectSourceFolder?.name || 'Nenhum arquivo ou pasta selecionado';
    $('#copyProjectSourcePath').textContent = copyProjectSourceFolder?.displayPath ||
      copyProjectSourceFolder?.path || 'Escolha um ou vários arquivos, ou uma pasta completa.';
  }
  if ($('#copyProjectDestinationName')) {
    if (data.destinationPath && copyProjectDestinationFolder?.path !== data.destinationPath) {
      const parts = String(data.destinationPath).split(/[\\/]/).filter(Boolean);
      copyProjectDestinationFolder = {
        path: data.destinationPath,
        name: parts.at(-1) || data.destinationPath,
        kind: 'folder'
      };
    }
    $('#copyProjectDestinationName').textContent = copyProjectDestinationFolder?.name || 'Nenhuma pasta selecionada';
    $('#copyProjectDestinationPath').textContent = copyProjectDestinationFolder?.path || 'Arquivos com o mesmo nome serão substituídos neste local.';
  }
  const fixedCode = String(data.fixedCode || '');
  if ($('#copyProjectReceiveCode')) $('#copyProjectReceiveCode').textContent = fixedCode || (receiverActive ? (data.code || '------') : '------');
  if (statusBadge) statusBadge.textContent = phaseLabels[data.phase] || 'Parado';
  if ($('#copyProjectProgressTitle')) $('#copyProjectProgressTitle').textContent = titleLabels[data.phase] || 'Aguardando';
  if ($('#copyProjectProgressPercent')) $('#copyProjectProgressPercent').textContent = `${percent}%`;
  if (progressBar) {
    progressBar.style.width = `${percent}%`;
    progressBar.classList.toggle('copy-project-indeterminate',
      busy && total === 0);
  }
  let detail = 'Escolha se este computador vai enviar ou receber.';
  if (waiting) detail = 'Este computador está visível e pronto para receber pela rede local.';
  else if (data.phase === 'sharing') detail = 'Arquivos disponíveis somente nesta rede local. Escolha esta Hook Center no celular.';
  else if (data.phase === 'paused') detail = 'Rede desconectada. A transferência continua automaticamente quando a conexão voltar.';
  else if (data.phase === 'discovering') detail = 'Conectando ao computador escolhido...';
  else if (data.phase === 'preparing') detail = 'Preparando a lista de arquivos para envio.';
  else if (data.phase === 'checking') detail = 'Preparando os arquivos no destino.';
  else if (data.phase === 'sending' || data.phase === 'receiving') {
    const doneMb = done / (1024 * 1024);
    const totalMb = total / (1024 * 1024);
    detail = `${doneMb.toFixed(1)} de ${totalMb.toFixed(1)} MB`;
    if (data.fileCount > 0) detail += ` • Arquivo ${Math.min(data.fileIndex || 0, data.fileCount)} de ${data.fileCount}`;
  } else if (data.phase === 'completed') detail = data.result || 'Transferência concluída.';
  else if (data.phase === 'error') detail = data.error || 'Não foi possível concluir a transferência.';
  if ($('#copyProjectProgressText')) $('#copyProjectProgressText').textContent = detail;
  if ($('#copyProjectCurrentFile')) $('#copyProjectCurrentFile').textContent = data.currentFile || data.peerName || '';

  const devices = Array.isArray(data.devices) ? data.devices.filter((device) => device?.id) : [];
  if (data.targetDeviceId) copyProjectSelectedDeviceId = String(data.targetDeviceId);
  if (!devices.some((device) => device.id === copyProjectSelectedDeviceId) && !busy) {
    copyProjectSelectedDeviceId = devices.length === 1 ? String(devices[0].id) : '';
  }
  if (devicesList) {
    devicesList.innerHTML = devices.length
      ? devices.map((device) => {
          const selected = device.id === copyProjectSelectedDeviceId;
          return `<button class="copy-project-device${selected ? ' selected' : ''}" type="button" ` +
            `role="radio" aria-checked="${selected}" data-copy-project-device-id="${device.id}">` +
            `<span>${escapeHtml(device.name || 'Hook Center')}</span>` +
            `<small>${escapeHtml(device.address || 'Rede local')}</small></button>`;
        }).join('')
      : '<p class="muted">Nenhum computador disponível. Abra o Drop Hook no outro PC.</p>';
  }

  const operationActive = busy || data.sharing;
  if (sourceButton) sourceButton.disabled = operationActive;
  if (sourceFileButton) sourceFileButton.disabled = operationActive;
  if (destinationButton) destinationButton.disabled = operationActive;
  if (refreshDevicesButton) refreshDevicesButton.disabled = operationActive;
  if (sendButton) sendButton.disabled = operationActive || !copyProjectSourceFolder || !copyProjectSelectedDeviceId;
  if (shareButton) {
    // O receptor fica permanentemente em "waiting" para aceitar celular/PC.
    // Isso nao conflita com disponibilizar um arquivo para o celular: somente
    // uma transferencia realmente ativa (sending/receiving/preparing) deve
    // bloquear esta acao. Antes, o waiting obrigava o usuario a clicar em
    // Enviar para outro PC apenas para liberar este botao.
    shareButton.disabled = busy || (!data.sharing && !copyProjectSourceFolder);
    shareButton.textContent = data.sharing ? 'Parar de disponibilizar' : 'Disponibilizar para celular';
  }
  cancelButton?.classList.toggle('hidden', !busy);
  openButton?.classList.toggle('hidden', !(data.phase === 'completed' && data.receivedPath));
}

async function selectCopyProjectFolder(mode) {
  try {
    const result = await window.hookUpdateCenter.selectCopyProjectFolder(mode);
    if (result?.canceled) return;
    const selectedPaths = Array.isArray(result.paths) && result.paths.length
      ? result.paths
      : [result.path].filter(Boolean);
    const folder = { path: result.path, name: result.name || result.path,
      paths: selectedPaths,
      displayPath: selectedPaths.length > 1
        ? selectedPaths.map((selected) => selected.split(/[\\/]/).filter(Boolean).at(-1)).join(' • ')
        : result.path,
      kind: result.kind || (mode === 'send-file' ? 'file' : 'folder') };
    if (mode === 'receive') {
      copyProjectDestinationFolder = folder;
      renderCopyProjectState(await window.hookUpdateCenter.startCopyProjectReceive({
        destinationPath: folder.path
      }));
    } else {
      copyProjectSourceFolder = folder;
      renderCopyProjectState();
    }
  } catch (error) {
    showModal({ title: 'Drop Hook', message: friendlyError(error, 'Não foi possível escolher o arquivo ou a pasta.'), type: 'error' });
  }
}

async function sendCopyProjectFolder() {
  if (!copyProjectSourceFolder || copyProjectIsBusy()) return;
  if (!copyProjectSelectedDeviceId) return;
  try {
    await window.hookUpdateCenter.sendCopyProject({
      sourcePath: copyProjectSourceFolder.path,
      sourcePaths: copyProjectSourceFolder.paths,
      deviceId: copyProjectSelectedDeviceId
    });
  } catch (error) {
    // O estado detalhado também chega pelo evento, mas o modal torna a falha
    // de descoberta/rede inequívoca quando o usuário está em outra aba.
    showModal({ title: 'Drop Hook', message: friendlyError(error, 'Não foi possível enviar os arquivos.'), type: 'error' });
  }
}

async function toggleCopyProjectShare() {
  try {
    if (copyProjectState?.sharing) {
      renderCopyProjectState(await window.hookUpdateCenter.stopCopyProjectShare());
      return;
    }
    if (!copyProjectSourceFolder) return;
    renderCopyProjectState(await window.hookUpdateCenter.startCopyProjectShare({
      sourcePath: copyProjectSourceFolder.path,
      sourcePaths: copyProjectSourceFolder.paths
    }));
  } catch (error) {
    showModal({ title: 'Drop Hook', message: friendlyError(error, 'Não foi possível disponibilizar os arquivos.'), type: 'error' });
  }
}

async function refreshCopyProjectState() {
  try { renderCopyProjectState(await window.hookUpdateCenter.getCopyProjectState()); } catch (_) {}
}

function configurePlatformSpecificTools() {
  const grandMa2MidiCard = $('#hookMidiGrandMa2Card');
  grandMa2MidiCard?.classList.toggle('hidden', HOOK_CENTER_IS_MACOS);
}

function readHookMarkerSettings() {
  const settings = {
    fps: 30,
    offset: '00:00:00:00',
    resolumeHost: '127.0.0.1',
    resolumePort: Number($('#hookMarkerResolumePort')?.value || 7000),
    resolumeWebPort: Number($('#hookMarkerResolumeWebPort')?.value || 8080),
    resolumeIncludeMarkers: $('#hookMarkerResolumeIncludeMarkers')?.checked !== false,
    resolumeFirstColumn: 1
  };
  if (!HOOK_CENTER_IS_MACOS) {
    Object.assign(settings, {
      sequence: Number($('#hookMarkerSequence')?.value || 1),
      executorPage: Number($('#hookMarkerExecutorPage')?.value || 1),
      executor: Number($('#hookMarkerExecutor')?.value || 1),
      timecodePool: Number($('#hookMarkerTimecodePool')?.value || 1),
      timecodeSlot: Number($('#hookMarkerTimecodeSlot')?.value || 2)
    });
  }
  return settings;
}

function applyHookMarkerSettings(settings = {}) {
  const fields = {
    hookMarkerResolumePort: settings.resolumePort,
    hookMarkerResolumeWebPort: settings.resolumeWebPort
  };
  if (!HOOK_CENTER_IS_MACOS) {
    Object.assign(fields, {
      hookMarkerSequence: settings.sequence,
      hookMarkerExecutorPage: settings.executorPage,
      hookMarkerExecutor: settings.executor,
      hookMarkerTimecodePool: settings.timecodePool,
      hookMarkerTimecodeSlot: settings.timecodeSlot
    });
  }
  Object.entries(fields).forEach(([id, value]) => {
    const input = $(`#${id}`);
    if (input && value !== undefined && value !== null) input.value = String(value);
  });
  const includeMarkers = $('#hookMarkerResolumeIncludeMarkers');
  if (includeMarkers) {
    includeMarkers.checked = settings.resolumeIncludeMarkers !== false;
  }
  updateHookMarkerGrandMa2Summary();
}

function updateHookMarkerGrandMa2Summary(settings = readHookMarkerSettings()) {
  const summary = $('#hookMarkerGrandMa2Summary');
  if (!summary || HOOK_CENTER_IS_MACOS) return;
  const positive = (value, fallback) => Math.max(1, Math.round(Number(value) || fallback));
  summary.textContent = [
    `Seq ${positive(settings.sequence, 1)}`,
    `Página ${positive(settings.executorPage, 1)}`,
    `Exec ${positive(settings.executor, 1)}`,
    `TC ${positive(settings.timecodePool, 1)}`,
    `MTC ${Math.min(8, positive(settings.timecodeSlot, 2))}`
  ].join(' · ');
}

async function resetHookMarkerGrandMa2Settings() {
  const defaults = {
    hookMarkerSequence: 1,
    hookMarkerExecutorPage: 1,
    hookMarkerExecutor: 1,
    hookMarkerTimecodePool: 1,
    hookMarkerTimecodeSlot: 2
  };
  Object.entries(defaults).forEach(([id, value]) => {
    const input = $(`#${id}`);
    if (input) input.value = String(value);
  });
  updateHookMarkerGrandMa2Summary();
  await saveHookMarkerSettingsFromUi();
}

function hookMarkerTimecode(seconds, fps) {
  const rate = Math.max(1, Math.round(Number(fps) || 30));
  let framesTotal = Math.max(0, Math.round((Number(seconds) || 0) * rate));
  const frames = framesTotal % rate;
  framesTotal = Math.floor(framesTotal / rate);
  const secs = framesTotal % 60;
  framesTotal = Math.floor(framesTotal / 60);
  const minutes = framesTotal % 60;
  const hours = Math.floor(framesTotal / 60);
  return [hours, minutes, secs, frames]
    .map((value) => String(value).padStart(2, '0')).join(':');
}

function hookMarkerSongSelectionKey(nextState = hookMarkerState) {
  return `${String(nextState?.projectPath || '').trim()}|${String(nextState?.projectName || '').trim()}`;
}

function syncHookMarkerSongSelection(songs) {
  if (!hookMarkerState?.connected) return;
  const projectKey = hookMarkerSongSelectionKey();
  const availableIds = new Set(songs.map((song) => String(song.id)));
  if (projectKey !== hookMarkerSelectionProjectKey) {
    hookMarkerSelectionProjectKey = projectKey;
    hookMarkerSelectedSongIds = new Set(availableIds);
  } else {
    // Músicas que acabaram de aparecer no projeto entram selecionadas; as
    // escolhas já feitas pelo usuário continuam intactas.
    for (const id of availableIds) {
      if (!hookMarkerKnownSongIds.has(id)) hookMarkerSelectedSongIds.add(id);
    }
    hookMarkerSelectedSongIds = new Set(
      [...hookMarkerSelectedSongIds].filter((id) => availableIds.has(id)));
  }
  hookMarkerKnownSongIds = availableIds;
}

function selectedHookMarkerSongIds(songs = []) {
  return songs
    .map((song) => String(song.id))
    .filter((id) => hookMarkerSelectedSongIds.has(id));
}

function updateHookMarkerSongSelectionControls(songs = []) {
  const selectedCount = selectedHookMarkerSongIds(songs).length;
  const count = $('#hookMarkerSelectedSongCount');
  if (count) count.textContent = `${selectedCount} de ${songs.length} selecionada${selectedCount === 1 ? '' : 's'}`;
  const selectAll = $('#hookMarkerSelectAllSongsButton');
  const clear = $('#hookMarkerClearSongsButton');
  if (selectAll) selectAll.disabled = hookMarkerBusy || !songs.length || selectedCount === songs.length;
  if (clear) clear.disabled = hookMarkerBusy || selectedCount === 0;
}

function setAllHookMarkerSongsSelected(selected) {
  const songs = Array.isArray(hookMarkerState?.songs) ? hookMarkerState.songs : [];
  hookMarkerSelectedSongIds = selected
    ? new Set(songs.map((song) => String(song.id)))
    : new Set();
  renderHookMarkerState();
}

function renderHookMarkerPreview() {
  const list = $('#hookMarkerPreviewList');
  if (!list) return;
  const markers = Array.isArray(hookMarkerState?.markers) ? hookMarkerState.markers : [];
  const songs = Array.isArray(hookMarkerState?.songs) ? hookMarkerState.songs : [];
  if (!hookMarkerState?.connected) {
    list.innerHTML = '<p class="muted">Conecte o REAPER para visualizar os marcadores.</p>';
    return;
  }
  if (!songs.length && !markers.length) {
    list.innerHTML = '<p class="muted">O projeto aberto não possui regiões de música nem marcadores.</p>';
    return;
  }
  const settings = readHookMarkerSettings();
  updateHookMarkerGrandMa2Summary(settings);
  const fps = Math.max(1, Math.round(settings.fps || 30));
  const songHtml = songs.map((song, songIndex) => {
    const selected = hookMarkerSelectedSongIds.has(String(song.id));
    const start = Number(song.start) || 0;
    const end = Math.max(start, Number(song.end) || start);
    const contained = markers.filter((marker) => {
      const position = Number(marker.position) || 0;
      return position > start + 0.0005 && position < end - 0.0005;
    });
    const cues = [
      { id: `region-${song.id}`, name: song.name, position: 0, regionStart: true },
      ...contained.map((marker) => ({ ...marker, position: Math.max(0, (Number(marker.position) || 0) - start) }))
    ];
    const savedOffset = Number(
      hookMarkerState?.grandMa2Map?.assignments?.[`region:${song.id}`]);
    const targetOffset = Number.isSafeInteger(savedOffset) && savedOffset >= 0
      ? savedOffset : songIndex;
    const targetSummary = `Sequence ${(settings.sequence || 1) + targetOffset} · Executor ${settings.executorPage || 1}.${(settings.executor || 1) + targetOffset} · Timecode ${(settings.timecodePool || 1) + targetOffset}`;
    const songTitle = escapeHtml(song.name || `Música ${songIndex + 1}`);
    const songSelector = `<label class="hook-marker-song-select">
          <input type="checkbox" data-hook-marker-song-index="${songIndex}"${selected ? ' checked' : ''} aria-label="Selecionar ${songTitle}" />
          <strong>${songTitle}</strong>
        </label>`;
    return `
      <div class="hook-marker-song-heading${selected ? '' : ' is-unselected'}">
        ${songSelector}
        <span>${targetSummary}</span>
      </div>
      ${cues.map((cue, cueIndex) => `
          <div class="hook-marker-preview-item is-grandma${cue.regionStart ? ' is-region-start' : ''}${selected ? '' : ' is-song-unselected'}">
            <strong>${cueIndex + 1}</strong>
            <span title="${escapeHtml(cue.name || '')}">${escapeHtml(cue.name || `Cue ${cueIndex + 1}`)}${cue.regionStart ? ' — início da região' : ''}</span>
            <code>${hookMarkerTimecode(Number(cue.position) || 0, fps)}</code>
          </div>`).join('')}`;
  }).join('');
  list.innerHTML = songHtml ||
    '<p class="muted">Não existem regiões de música válidas para exportar ao grandMA2.</p>';
  list.querySelectorAll('[data-hook-marker-song-index]').forEach((checkbox) => {
    checkbox.addEventListener('change', () => {
      const song = songs[Number(checkbox.dataset.hookMarkerSongIndex)];
      if (!song) return;
      const id = String(song.id);
      if (checkbox.checked) hookMarkerSelectedSongIds.add(id);
      else hookMarkerSelectedSongIds.delete(id);
      renderHookMarkerState();
    });
  });
}

function renderResolumeToolPreview() {
  const list = $('#resolumeToolPreviewList');
  if (!list) return;
  const connected = hookMarkerState?.connected === true;
  const mapCreated = hookMarkerState?.resolumeMap?.created === true;
  const pendingCueCount = Math.max(0,
    Number(hookMarkerState?.resolumeMap?.pendingCueCount) || 0);
  const cues = Array.isArray(hookMarkerState?.resolumeMap?.cues)
    ? hookMarkerState.resolumeMap.cues : [];
  const { musicCount, markerCount } = resolumeMapUserCounts(cues);
  const countLabel = !mapCreated
    ? 'Mapa não criado'
    : `${musicCount} música${musicCount === 1 ? '' : 's'} · ${markerCount} marcador${markerCount === 1 ? '' : 'es'}${
        pendingCueCount > 0 ? ` · ${pendingCueCount} ${pendingCueCount === 1 ? 'item novo' : 'itens novos'}` : ''}`;
  const countBadge = $('#resolumeToolMapCountBadge');
  if (countBadge) countBadge.textContent = countLabel;
  if (!connected) {
    list.innerHTML = '<p class="muted">Conecte o REAPER para visualizar o mapa de colunas.</p>';
    return;
  }
  if (!mapCreated) {
    list.innerHTML = '<p class="muted">Clique em <strong>Criar mapa</strong> para numerar as regiões e os marcadores internos e gravar o mapa no projeto.</p>';
    return;
  }
  if (!cues.length) {
    list.innerHTML = pendingCueCount > 0
      ? '<p class="muted">Há itens novos no projeto. Clique em <strong>Criar mapa</strong> para acrescentá-los sem alterar as colunas existentes.</p>'
      : '<p class="muted">Não existem regiões de música nem marcadores internos para mapear. Marcadores soltos não ocupam colunas.</p>';
    return;
  }
  list.innerHTML = cues.map((cue) => {
    const isRegionStart = cue.sourceType === 'region_start' || cue.regionStart === true;
    const deckName = escapeHtml(cue.deckName || `Música ${cue.deck || ''}`);
    const columnName = escapeHtml(cue.columnName ||
      cue.markerName || (isRegionStart ? 'Início' : 'Marcador'));
    return `
      <div class="hook-marker-preview-item resolume-tool-preview-item${isRegionStart ? ' is-region-start' : ''}">
        <strong title="${deckName}">${deckName}</strong>
        <strong>${Number(cue.column) || '—'}</strong>
        <span title="${columnName}">${columnName}</span>
        <code>${escapeHtml(cue.timecode || hookMarkerTimecode(cue.positionSeconds, 30))}</code>
      </div>`;
  }).join('');
}

function resolumeMapUserCounts(cues = []) {
  const mappedCues = Array.isArray(cues) ? cues : [];
  const musicDecks = new Set();
  let markerCount = 0;
  mappedCues.forEach((cue) => {
    const isRegionStart = cue?.sourceType === 'region_start' ||
      cue?.regionStart === true;
    if (isRegionStart) {
      const deck = Number(cue?.deck);
      musicDecks.add(Number.isFinite(deck) && deck > 0
        ? `deck:${deck}` : `song:${cue?.songId || musicDecks.size}`);
    } else {
      markerCount += 1;
    }
  });
  return { musicCount: musicDecks.size, markerCount };
}

function renderHookMarkerRuntimeState(nextState) {
  if (nextState) hookMarkerRuntimeState = nextState;
  const active = hookMarkerRuntimeState?.active === true;
  const button = $('#hookMarkerRunResolumeButton');
  const status = $('#hookMarkerResolumeRuntimeStatus');
  if (button) {
    button.textContent = active
      ? 'Encerrar conexão REAPER → Resolume'
      : 'Iniciar conexão REAPER → Resolume';
    button.classList.toggle('is-running', active);
  }
  if (status) {
    if (hookMarkerRuntimeState?.lastError) {
      status.textContent = hookMarkerRuntimeState.lastError;
      status.classList.add('is-error');
    } else if (active) {
      const lastCue = Number(hookMarkerRuntimeState.lastTriggeredCue) || 0;
      status.textContent = hookMarkerRuntimeState.resolumePaused
        ? `Ativo. REAPER parado; Resolume pausado${
          hookMarkerRuntimeState.selectedColumn
            ? ` no deck ${hookMarkerRuntimeState.selectedDeck || '—'}, coluna ${hookMarkerRuntimeState.selectedColumn}` : ''}.`
        : lastCue > 0
        ? `Ativo. Último cue enviado: ${lastCue}.`
        : `Ativo com ${hookMarkerRuntimeState.cueCount || 0} cues. Aguardando o Play do REAPER.`;
      status.classList.remove('is-error');
    } else {
      status.textContent = 'Conexão desligada.';
      status.classList.remove('is-error');
    }
  }
}

function renderHookMarkerState(nextState, { applySettings = false } = {}) {
  if (nextState) hookMarkerState = nextState;
  if (applySettings && hookMarkerState?.settings) applyHookMarkerSettings(hookMarkerState.settings);
  const connected = hookMarkerState?.connected === true;
  const markers = Array.isArray(hookMarkerState?.markers) ? hookMarkerState.markers : [];
  const songs = Array.isArray(hookMarkerState?.songs) ? hookMarkerState.songs : [];
  const resolumeMapCreated = hookMarkerState?.resolumeMap?.created === true;
  const resolumePendingCueCount = Math.max(0,
    Number(hookMarkerState?.resolumeMap?.pendingCueCount) || 0);
  const resolumeCues = Array.isArray(hookMarkerState?.resolumeMap?.cues)
    ? hookMarkerState.resolumeMap.cues : [];
  const resolumeCounts = resolumeMapUserCounts(resolumeCues);
  syncHookMarkerSongSelection(songs);
  const selectedSongCount = selectedHookMarkerSongIds(songs).length;
  const badge = $('#hookMarkerStatusBadge');
  if (badge) badge.textContent = hookMarkerRefreshMessage ||
    (connected ? 'REAPER conectado' : 'Aguardando REAPER');
  $('#hookMarkerProjectName').textContent = connected
    ? (hookMarkerState.projectName || 'Projeto sem nome')
    : 'Nenhum projeto conectado';
  $('#hookMarkerProjectPath').textContent = connected
    ? (hookMarkerState.projectPath || 'Projeto ainda não foi salvo em disco.')
    : 'Abra o REAPER e carregue um projeto com marcadores.';
  $('#hookMarkerCountBadge').textContent = `${songs.length} música${songs.length === 1 ? '' : 's'} · ${markers.length} marcador${markers.length === 1 ? '' : 'es'}`;
  const resolumeStatusBadge = $('#resolumeToolStatusBadge');
  if (resolumeStatusBadge) {
    resolumeStatusBadge.textContent = hookMarkerRefreshMessage ||
      (connected ? 'REAPER conectado' : 'Aguardando REAPER');
  }
  const resolumeProjectName = $('#resolumeToolProjectName');
  if (resolumeProjectName) {
    resolumeProjectName.textContent = connected
      ? (hookMarkerState.projectName || 'Projeto sem nome')
      : 'Nenhum projeto conectado';
  }
  const resolumeProjectPath = $('#resolumeToolProjectPath');
  if (resolumeProjectPath) {
    resolumeProjectPath.textContent = connected
      ? (hookMarkerState.projectPath || 'Projeto ainda não foi salvo em disco.')
      : 'Abra o REAPER e carregue um projeto com marcadores.';
  }
  const resolumeCountBadge = $('#resolumeToolCountBadge');
  if (resolumeCountBadge) {
    resolumeCountBadge.textContent = !resolumeMapCreated
      ? 'Mapa não criado'
      : `${resolumeCounts.musicCount} música${resolumeCounts.musicCount === 1 ? '' : 's'} · ${resolumeCounts.markerCount} marcador${resolumeCounts.markerCount === 1 ? '' : 'es'}${
          resolumePendingCueCount > 0
            ? ` · ${resolumePendingCueCount} ${resolumePendingCueCount === 1 ? 'item novo' : 'itens novos'}` : ''}`;
  }
  const canUseResolume = connected && resolumeMapCreated &&
    resolumeCues.length > 0 && !hookMarkerBusy;
  const grandMa2Button = $('#hookMarkerExportGrandMa2Button');
  if (grandMa2Button) {
    grandMa2Button.disabled = HOOK_CENTER_IS_MACOS || !connected ||
      !songs.length || selectedSongCount === 0 || hookMarkerBusy;
  }
  const runResolumeButton = $('#hookMarkerRunResolumeButton');
  if (runResolumeButton) {
    runResolumeButton.disabled = !canUseResolume && hookMarkerRuntimeState?.active !== true;
  }
  const createResolumeMapButton = $('#hookMarkerCreateResolumeMapButton');
  if (createResolumeMapButton) {
    createResolumeMapButton.disabled = !connected || !songs.length || hookMarkerBusy;
    createResolumeMapButton.textContent = 'Criar mapa';
  }
  const createResolumeProjectButton = $('#hookMarkerCreateResolumeProjectButton');
  if (createResolumeProjectButton) {
    createResolumeProjectButton.disabled = !connected || !songs.length || hookMarkerBusy;
  }
  const addResolumeSongsButton = $('#hookMarkerAddResolumeSongsButton');
  if (addResolumeSongsButton) {
    addResolumeSongsButton.disabled = !connected || !songs.length || hookMarkerBusy;
  }
  const grandMaRefreshButton = $('#hookMarkerRefreshButton');
  if (grandMaRefreshButton) {
    grandMaRefreshButton.disabled = hookMarkerBusy || hookMarkerRefreshing;
    grandMaRefreshButton.textContent = hookMarkerRefreshing
      ? 'Atualizando…' : 'Atualizar marcadores';
  }
  const resolumeRefreshButton = $('#resolumeToolRefreshButton');
  if (resolumeRefreshButton) {
    resolumeRefreshButton.disabled = hookMarkerBusy || hookMarkerRefreshing;
    resolumeRefreshButton.textContent = hookMarkerRefreshing
      ? 'Atualizando…' : 'Atualizar marcadores';
  }
  updateHookMarkerSongSelectionControls(songs);
  renderHookMarkerPreview();
  renderResolumeToolPreview();
}

async function refreshHookMarkerState({
  applySettings = true, showFeedback = false
} = {}) {
  if (hookMarkerRefreshing) return;
  if (showFeedback) {
    hookMarkerRefreshing = true;
    hookMarkerRefreshMessage = '';
    if (hookMarkerRefreshMessageTimer) {
      clearTimeout(hookMarkerRefreshMessageTimer);
      hookMarkerRefreshMessageTimer = 0;
    }
    renderHookMarkerState();
  }
  try {
    const nextState = await window.hookUpdateCenter.getHookMarkerState({
      forceRefresh: showFeedback
    });
    renderHookMarkerState(nextState, { applySettings });
    renderHookMarkerRuntimeState(await window.hookUpdateCenter.getHookMarkerRuntimeState());
    if (showFeedback) {
      const songCount = Array.isArray(nextState?.songs)
        ? nextState.songs.length : 0;
      const markerCount = Array.isArray(nextState?.markers)
        ? nextState.markers.length : 0;
      hookMarkerRefreshMessage =
        `${songCount} música${songCount === 1 ? '' : 's'} · ${markerCount} marcador${markerCount === 1 ? '' : 'es'} atualizados`;
    }
  } catch (error) {
    hookMarkerState = { connected: false, markers: [], songs: [] };
    renderHookMarkerState();
    showModal({
      title: selectedToolsPanel === 'resolume' ? 'Resolume' : 'grandMA2',
      message: friendlyError(error, 'Não foi possível ler os marcadores do REAPER.'),
      type: 'error'
    });
  } finally {
    if (showFeedback) {
      hookMarkerRefreshing = false;
      renderHookMarkerState();
      hookMarkerRefreshMessageTimer = setTimeout(() => {
        hookMarkerRefreshMessage = '';
        hookMarkerRefreshMessageTimer = 0;
        renderHookMarkerState();
      }, 2200);
    }
  }
}

async function toggleHookMarkerResolumeRuntime() {
  if (hookMarkerBusy) return;
  hookMarkerBusy = true;
  renderHookMarkerState();
  try {
    const runtime = hookMarkerRuntimeState?.active
      ? await window.hookUpdateCenter.stopHookMarkerResolume()
      : await window.hookUpdateCenter.startHookMarkerResolume(readHookMarkerSettings());
    renderHookMarkerRuntimeState(runtime);
  } catch (error) {
    showModal({ title: 'Resolume', message: friendlyError(error, 'Não foi possível alterar a conexão com o Resolume.'), type: 'error' });
  } finally {
    hookMarkerBusy = false;
    renderHookMarkerState();
  }
}

async function createHookMarkerResolumeMapFromUi() {
  if (hookMarkerBusy ||
      typeof window.hookUpdateCenter.createHookMarkerResolumeMap !== 'function') return;
  hookMarkerBusy = true;
  renderHookMarkerState();
  try {
    const state = await window.hookUpdateCenter.createHookMarkerResolumeMap(
      readHookMarkerSettings());
    renderHookMarkerState(state, { applySettings: false });
    const cues = Array.isArray(state?.resolumeMap?.cues)
      ? state.resolumeMap.cues : [];
    const counts = resolumeMapUserCounts(cues);
    showModal({
      title: 'Mapa Resolume criado',
      message: `${counts.musicCount} música${counts.musicCount === 1 ? '' : 's'} e ${counts.markerCount} marcador${counts.markerCount === 1 ? '' : 'es'} no modo ${
        state?.settings?.resolumeIncludeMarkers === false
          ? 'somente regiões' : 'regiões e marcadores'}.

Os dois modos foram atualizados e gravados no projeto do REAPER. Salve o projeto para persistir a alteração no arquivo .RPP.`,
      type: 'success'
    });
  } catch (error) {
    showModal({
      title: 'Mapa Resolume',
      message: friendlyError(error, 'Não foi possível criar o Mapa Resolume.'),
      type: 'error'
    });
  } finally {
    hookMarkerBusy = false;
    renderHookMarkerState();
  }
}

async function createHookMarkerResolumeProjectFromUi() {
  if (hookMarkerBusy ||
      typeof window.hookUpdateCenter.createHookMarkerResolumeProject !== 'function') return;
  const confirmed = await confirmModal({
    title: 'Criar projeto no Resolume',
    message: `Antes de continuar, abra uma composição nova e vazia no Resolume.

Os decks vazios existentes serão removidos. A Hook Center criará os decks das músicas e salvará o resultado em outro arquivo .avc.

Se a composição aberta não estiver nova e vazia, cancele e prepare-a antes de tentar novamente.`,
    type: 'info',
    okText: 'Criar projeto',
    cancelText: 'Cancelar'
  });
  if (!confirmed) return;
  hookMarkerBusy = true;
  renderHookMarkerState();
  showBlockingModal({
    title: 'Criando projeto no Resolume',
    message: 'Aguarde enquanto o Arena prepara as músicas, os marcadores e o arquivo .avc.\n\nNão feche o Resolume nem a Hook Center.'
  });
  try {
    const result = await window.hookUpdateCenter.createHookMarkerResolumeProject(
      readHookMarkerSettings());
    if (result?.cancelled) {
      closeBlockingModal();
      return;
    }
    renderHookMarkerState(await window.hookUpdateCenter.getHookMarkerState());
    const musicCount = Number(result.musicCount ?? result.deckCount) || 0;
    const markerCount = Number(result.markerCount) || 0;
    showModal({
      title: 'Projeto Resolume criado',
      message: `${musicCount} música${musicCount === 1 ? '' : 's'} e ${markerCount} marcador${markerCount === 1 ? '' : 'es'} foram preparados${
        result.includeMarkers === false ? ' sem considerar marcadores' : ''}.

Arquivo salvo em:
${result.filePath}`,
      type: 'success'
    });
  } catch (error) {
    console.error('Falha ao criar projeto no Resolume:', error);
    showModal({
      title: 'Criar projeto no Resolume',
      message: cleanErrorMessage(error) ||
        'Não foi possível criar o projeto no Resolume.',
      type: 'error'
    });
  } finally {
    closeBlockingModal();
    hookMarkerBusy = false;
    renderHookMarkerState();
  }
}

async function addHookMarkerResolumeSongsFromUi() {
  if (hookMarkerBusy ||
      typeof window.hookUpdateCenter.addHookMarkerResolumeSongs !== 'function') return;
  hookMarkerBusy = true;
  renderHookMarkerState();
  showBlockingModal({
    title: 'Adicionando músicas ao Resolume',
    message: 'Aguarde enquanto a Hook Center identifica e prepara somente as músicas novas.\n\nAs músicas atuais e seus vídeos não serão apagados.'
  });
  try {
    const result = await window.hookUpdateCenter.addHookMarkerResolumeSongs(
      readHookMarkerSettings());
    renderHookMarkerState(await window.hookUpdateCenter.getHookMarkerState({
      forceRefresh: true
    }));
    if (!result?.addedDeckCount) {
      showModal({
        title: 'Adicionar músicas',
        message: 'Nenhuma música nova foi encontrada. A composição já possui todas as músicas deste projeto.',
        type: 'info'
      });
      return;
    }
    const addedMusicCount = Number(
      result.addedMusicCount ?? result.addedDeckCount) || 0;
    const addedMarkerCount = Number(result.addedMarkerCount) || 0;
    showModal({
      title: 'Músicas adicionadas',
      message: `${addedMusicCount} música${addedMusicCount === 1 ? ' nova' : 's novas'} e ${addedMarkerCount} marcador${addedMarkerCount === 1 ? '' : 'es'} foram preparados.${
        result.saved === false
          ? '\n\nO Arena não confirmou o salvamento automático. Salve a composição pelo próprio Resolume.'
          : '\n\nA composição aberta foi salva pelo Arena.'}`,
      type: 'success'
    });
  } catch (error) {
    console.error('Falha ao adicionar músicas no Resolume:', error);
    showModal({
      title: 'Adicionar músicas',
      message: cleanErrorMessage(error) ||
        'Não foi possível adicionar as músicas ao Resolume.',
      type: 'error'
    });
  } finally {
    closeBlockingModal();
    hookMarkerBusy = false;
    renderHookMarkerState();
  }
}

async function saveHookMarkerSettingsFromUi() {
  updateHookMarkerGrandMa2Summary();
  renderHookMarkerPreview();
  try {
    await window.hookUpdateCenter.saveHookMarkerSettings(readHookMarkerSettings());
    if (hookMarkerRuntimeState?.active) {
      renderHookMarkerRuntimeState(await window.hookUpdateCenter.stopHookMarkerResolume());
    }
    renderHookMarkerState(await window.hookUpdateCenter.getHookMarkerState(), {
      applySettings: false
    });
  } catch (_) {}
}

async function exportHookMarkerGrandMa2() {
  if (HOOK_CENTER_IS_MACOS || hookMarkerBusy ||
      typeof window.hookUpdateCenter.exportHookMarkerGrandMa2 !== 'function') return;
  hookMarkerBusy = true;
  renderHookMarkerState();
  try {
    const songs = Array.isArray(hookMarkerState?.songs) ? hookMarkerState.songs : [];
    const selectedSongIds = selectedHookMarkerSongIds(songs);
    if (!selectedSongIds.length) {
      showModal({ title: 'grandMA2', message: 'Selecione pelo menos uma música na prévia.', type: 'info' });
      return;
    }
    const result = await window.hookUpdateCenter.exportHookMarkerGrandMa2({
      ...readHookMarkerSettings(),
      selectedSongIds
    });
    if (!result?.cancelled) showModal({
      title: 'Arquivos grandMA2 prontos',
      message: `${result.songCount} música(s) exportada(s): ${result.markerCount} cues em ${result.fileCount} arquivos XML.\n\nNo grandMA2, importe apenas "${result.installerMacroFileName || 'Importar tudo - nome do projeto'}" da pasta "macros" e execute-o uma vez. Ele prepara todas as músicas e importa os Timecodes automaticamente. Os macros individuais permanecem na pasta como recuperação.\n\nO mapa de Sequence, Executor e Timecode foi gravado no projeto. Salve o .rpp antes de levá-lo para outro computador.`,
      type: 'success'
    });
  } catch (error) {
    showModal({ title: 'grandMA2', message: friendlyError(error, 'Não foi possível exportar os arquivos grandMA2.'), type: 'error' });
  } finally {
    hookMarkerBusy = false;
    renderHookMarkerState();
  }
}

function setToolsPanel(panelName = 'rename') {
  const allowed = [
    'rename', 'create-project', 'add-project', 'cable',
    ...(!HOOK_CENTER_IS_MACOS ? ['hook-marker', 'midi'] : []),
    'resolume', 'copy-project', 'show-mode', 'pingpong'
  ];
  if (selectedToolsPanel === 'pingpong' && panelName !== 'pingpong' && pingPongGame.running) stopPingPongGame();
  selectedToolsPanel = allowed.includes(panelName) ? panelName : 'rename';
  $$('[data-tools-panel]').forEach((button) => {
    const active = button.dataset.toolsPanel === selectedToolsPanel;
    button.classList.toggle('active', active);
    button.setAttribute('aria-selected', String(active));
  });
  $$('[data-tools-panel-content]').forEach((panel) => {
    panel.classList.toggle('active', panel.dataset.toolsPanelContent === selectedToolsPanel);
  });
  if (selectedToolsPanel === 'rename') updateHookRenameControls();
  if (selectedToolsPanel === 'create-project') updateCreateProjectControls();
  if (selectedToolsPanel === 'add-project') updateAddProjectControls();
  if (selectedToolsPanel === 'cable') refreshDirectCableState();
  if (selectedToolsPanel === 'midi') refreshHookMidiState();
  if (selectedToolsPanel === 'copy-project') refreshCopyProjectState();
  if (selectedToolsPanel === 'show-mode') refreshMacShowMode();
  if (selectedToolsPanel === 'hook-marker' || selectedToolsPanel === 'resolume') {
    refreshHookMarkerState();
  }
  if (selectedToolsPanel === 'pingpong') requestAnimationFrame(resizePingPongCanvas);
}

function setupToolsSubmenu() {
  if (HOOK_CENTER_IS_MACOS) {
    const midiButton = document.querySelector('[data-tools-panel="midi"]');
    const midiPanel = document.querySelector('[data-tools-panel-content="midi"]');
    const grandMa2Button = document.querySelector('[data-tools-panel="hook-marker"]');
    const grandMa2Panel = document.querySelector('[data-tools-panel-content="hook-marker"]');
    midiButton?.setAttribute('hidden', '');
    midiButton?.setAttribute('aria-hidden', 'true');
    midiPanel?.setAttribute('hidden', '');
    midiPanel?.setAttribute('aria-hidden', 'true');
    grandMa2Button?.setAttribute('hidden', '');
    grandMa2Button?.setAttribute('aria-hidden', 'true');
    grandMa2Panel?.setAttribute('hidden', '');
    grandMa2Panel?.setAttribute('aria-hidden', 'true');
    document.querySelector('.tools-submenu')?.classList.add(
      'without-hook-midi', 'without-grandma2');
    if (selectedToolsPanel === 'midi' || selectedToolsPanel === 'hook-marker') {
      selectedToolsPanel = 'resolume';
    }
  }
  $$('[data-tools-panel]').forEach((button) => {
    button.addEventListener('click', () => setToolsPanel(button.dataset.toolsPanel));
  });
  $('#directCableRefreshButton')?.addEventListener('click', refreshDirectCableState);
  $('#directCableProjectSyncAdapterSelect')?.addEventListener('change', () => renderDirectCableChannel('projectSync', directCableState));
  $('#directCableTimecodeAdapterSelect')?.addEventListener('change', () => renderDirectCableChannel('timecode', directCableState));
  $('#directCableTimecodeBackupAdapterSelect')?.addEventListener('change', () => renderDirectCableChannel('timecodeBackup', directCableState));
  $('#directCableProjectSyncConfigureButton')?.addEventListener('click', () => configureDirectCableFromUi('projectSync'));
  $('#directCableTimecodeConfigureButton')?.addEventListener('click', () => configureDirectCableFromUi('timecode'));
  $('#directCableTimecodeBackupConfigureButton')?.addEventListener('click', () => configureDirectCableFromUi('timecodeBackup'));
  $('#directCableProjectSyncRestartButton')?.addEventListener('click', () => restartDirectCableFromUi('projectSync'));
  $('#directCableTimecodeRestartButton')?.addEventListener('click', () => restartDirectCableFromUi('timecode'));
  $('#directCableTimecodeBackupRestartButton')?.addEventListener('click', () => restartDirectCableFromUi('timecodeBackup'));
  $('#directCableProjectSyncDisconnectButton')?.addEventListener('click', () => disconnectDirectCableFromUi('projectSync'));
  $('#directCableTimecodeDisconnectButton')?.addEventListener('click', () => disconnectDirectCableFromUi('timecode'));
  $('#directCableTimecodeBackupDisconnectButton')?.addEventListener('click', () => disconnectDirectCableFromUi('timecodeBackup'));
  if (!HOOK_CENTER_IS_MACOS) {
    $('#hookMidiStartButton')?.addEventListener('click', createHookMidiPortFromUi);
    $('#hookMidiRefreshButton')?.addEventListener('click', refreshHookMidiState);
    $('#hookMidiInstallButton')?.addEventListener('click', installHookMidiComponentsFromUi);
    $('#hookMidiMtcSaveButton')?.addEventListener('click', saveHookMidiMtcOutputFromUi);
    $('#hookMidiMtcOutputName')?.addEventListener('keydown', (event) => {
      if (event.key === 'Enter') saveHookMidiMtcOutputFromUi();
    });
    $('#hookMidiMtcAutoButton')?.addEventListener('click', () =>
      setHookMidiMtcSwitchSource('auto'));
    $('#hookMidiMtcBackupButton')?.addEventListener('click', () =>
      setHookMidiMtcSwitchSource('b'));
    $('#hookMidiMtcPrimaryButton')?.addEventListener('click', () =>
      setHookMidiMtcSwitchSource('a'));
  }
  $('#hookMidiPortName')?.addEventListener('input', updateHookMidiNamePreview);
  $('#hookMidiPortName')?.addEventListener('keydown', (event) => {
    if (event.key === 'Enter') createHookMidiPortFromUi();
  });
  $('#hookMidiPortsList')?.addEventListener('click', (event) => {
    const button = event.target.closest('[data-hook-midi-remove]');
    if (button) removeHookMidiPortFromUi(button.dataset.hookMidiRemove);
  });
  $('#hookMidiLoopMidiButton')?.addEventListener('click', () => {
    window.hookUpdateCenter.openExternal(
      'https://www.tobias-erichsen.de/software/loopmidi.html');
  });
  $('#macShowModeToggleButton')?.addEventListener('click', toggleMacShowMode);
  $('#macShowModeRefreshButton')?.addEventListener('click', refreshMacShowMode);
  $('#copyProjectSelectSourceButton')?.addEventListener('click', () => selectCopyProjectFolder('send'));
  $('#copyProjectSelectFileButton')?.addEventListener('click', () => selectCopyProjectFolder('send-file'));
  $('#copyProjectSelectDestinationButton')?.addEventListener('click', () => selectCopyProjectFolder('receive'));
  $('#copyProjectSendButton')?.addEventListener('click', sendCopyProjectFolder);
  $('#copyProjectShareButton')?.addEventListener('click', toggleCopyProjectShare);
  $('#copyProjectRefreshDevicesButton')?.addEventListener('click', async () => {
    try { renderCopyProjectState(await window.hookUpdateCenter.refreshCopyProjectDevices()); } catch (_) {}
  });
  $('#copyProjectDevicesList')?.addEventListener('click', (event) => {
    const device = event.target.closest('[data-copy-project-device-id]');
    if (!device || copyProjectIsBusy()) return;
    copyProjectSelectedDeviceId = String(device.dataset.copyProjectDeviceId || '');
    renderCopyProjectState();
  });
  $('#copyProjectCancelButton')?.addEventListener('click', async () => {
    try { renderCopyProjectState(await window.hookUpdateCenter.cancelCopyProject()); } catch (_) {}
  });
  $('#copyProjectOpenDestinationButton')?.addEventListener('click', () => {
    window.hookUpdateCenter.openCopyProjectDestination().catch((error) => {
      showModal({ title: 'Drop Hook', message: friendlyError(error, 'Não foi possível abrir a pasta recebida.'), type: 'error' });
    });
  });
  $('#hookMarkerRefreshButton')?.addEventListener('click', () => refreshHookMarkerState({
    applySettings: false,
    showFeedback: true
  }));
  $('#resolumeToolRefreshButton')?.addEventListener('click', () => refreshHookMarkerState({
    applySettings: false,
    showFeedback: true
  }));
  if (!HOOK_CENTER_IS_MACOS) {
    $('#hookMarkerExportGrandMa2Button')?.addEventListener('click', exportHookMarkerGrandMa2);
  }
  $('#hookMarkerRunResolumeButton')?.addEventListener('click', toggleHookMarkerResolumeRuntime);
  $('#hookMarkerCreateResolumeMapButton')?.addEventListener('click', createHookMarkerResolumeMapFromUi);
  $('#hookMarkerCreateResolumeProjectButton')?.addEventListener('click', createHookMarkerResolumeProjectFromUi);
  $('#hookMarkerAddResolumeSongsButton')?.addEventListener('click', addHookMarkerResolumeSongsFromUi);
  $('#hookMarkerSelectAllSongsButton')?.addEventListener('click', () => {
    setAllHookMarkerSongsSelected(true);
  });
  $('#hookMarkerClearSongsButton')?.addEventListener('click', () => {
    setAllHookMarkerSongsSelected(false);
  });
  $('#hookMarkerResetGrandMa2Button')?.addEventListener('click', () => {
    resetHookMarkerGrandMa2Settings().catch(() => {});
  });
  [
    ...(!HOOK_CENTER_IS_MACOS ? [
      '#hookMarkerSequence', '#hookMarkerExecutorPage', '#hookMarkerExecutor',
      '#hookMarkerTimecodePool', '#hookMarkerTimecodeSlot'
    ] : []),
    '#hookMarkerResolumePort',
    '#hookMarkerResolumeWebPort',
    '#hookMarkerResolumeIncludeMarkers'
  ].forEach((selector) => {
    $(selector)?.addEventListener('change', saveHookMarkerSettingsFromUi);
  });
  [
    '#hookMarkerSequence', '#hookMarkerExecutorPage', '#hookMarkerExecutor',
    '#hookMarkerTimecodePool', '#hookMarkerTimecodeSlot'
  ].forEach((selector) => {
    $(selector)?.addEventListener('input', () => updateHookMarkerGrandMa2Summary());
  });
  window.hookUpdateCenter.onCopyProjectState(renderCopyProjectState);
  if (!HOOK_CENTER_IS_MACOS) {
    window.hookUpdateCenter.onHookMidiMtcSwitch((state) => {
      hookMidiState = { ...(hookMidiState || {}), mtcSwitch: state || {} };
      renderHookMidiAvailability();
    });
  }
  window.hookUpdateCenter.onHookMarkerRuntimeState(renderHookMarkerRuntimeState);
  window.hookUpdateCenter.onDirectCableStatus?.((state) => {
    directCableState = state;
    if (selectedToolsPanel === 'cable') renderDirectCableState(state);
  });
  setupPingPongGame();
  setToolsPanel(selectedToolsPanel);
}

function setView(viewName) {
  if (viewName !== 'tools' && pingPongGame.running) stopPingPongGame();
  $$('.nav-item').forEach((button) => button.classList.toggle('active', button.dataset.view === viewName));
  $$('.view').forEach((view) => view.classList.remove('active'));
  $(`#${viewName}View`).classList.add('active');
  document.body.classList.toggle('bridge-mode', viewName === 'bridge');
  document.body.classList.toggle('previous-mode', viewName === 'previous');
  document.body.classList.toggle('lyrics-mode', viewName === 'lyrics');
  document.body.classList.toggle('tools-mode', viewName === 'tools');
  updateDownloadCompactMode();
  if (viewName === 'home') refreshChatHook(!chatHookState).catch(() => {});
}

function formatDate(value) {
  if (!value) return '--';
  return new Date(value).toLocaleString('pt-BR');
}

function extractYoutubeId(url) {
  const value = String(url || '').trim();
  if (!value) return '';

  const embedMatch = value.match(/youtube\.com\/embed\/([^?&/]+)/i);
  if (embedMatch) return embedMatch[1];

  const watchMatch = value.match(/[?&]v=([^&]+)/i);
  if (watchMatch) return watchMatch[1];

  const shortMatch = value.match(/youtu\.be\/([^?&/]+)/i);
  if (shortMatch) return shortMatch[1];

  const shortsMatch = value.match(/youtube\.com\/shorts\/([^?&/]+)/i);
  if (shortsMatch) return shortsMatch[1];

  return '';
}

function normalizeYoutubeWatchUrl(url) {
  const id = extractYoutubeId(url);
  if (id) return `https://www.youtube.com/watch?v=${id}`;
  return String(url || '').trim();
}

function escapeHtml(value) {
  return String(value)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#039;');
}

function isChatHookHomeVisible() {
  return document.visibilityState !== 'hidden' && $('#homeView')?.classList.contains('active');
}

function chatHookInitials(name) {
  const parts = String(name || 'User').trim().split(/\s+/).filter(Boolean);
  return (parts.length > 1 ? `${parts[0][0]}${parts[parts.length - 1][0]}` : parts[0]?.slice(0, 2) || 'U').toUpperCase();
}

function formatChatHookTime(value) {
  const date = new Date(value || '');
  if (!Number.isFinite(date.getTime())) return '';
  return date.toLocaleString('pt-BR', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' });
}

function formatChatHookAudioTime(value) {
  const seconds = Math.max(0, Number(value) || 0);
  const minutes = Math.floor(seconds / 60);
  return `${minutes}:${String(Math.floor(seconds % 60)).padStart(2, '0')}`;
}

function initializeChatHookAudioPlayers(container) {
  container?.querySelectorAll('.chat-hook-message-audio').forEach((player) => {
    const audio = player.querySelector('audio');
    const toggle = player.querySelector('[data-chat-audio-action="toggle"]');
    const seek = player.querySelector('[data-chat-audio-seek]');
    const current = player.querySelector('[data-chat-audio-current]');
    const duration = player.querySelector('[data-chat-audio-duration]');
    if (!audio || !toggle || !seek || !current || !duration) return;
    let animationFrame = 0;
    const sync = () => {
      const total = Number.isFinite(audio.duration) ? audio.duration : 0;
      const elapsed = Number.isFinite(audio.currentTime) ? audio.currentTime : 0;
      const progress = total > 0 ? Math.min(100, (elapsed / total) * 100) : 0;
      toggle.textContent = audio.paused ? '▶' : '❚❚';
      toggle.setAttribute('aria-label', audio.paused ? 'Reproduzir áudio' : 'Pausar áudio');
      seek.value = String(progress);
      seek.style.setProperty('--chat-audio-progress', `${progress}%`);
      current.textContent = formatChatHookAudioTime(elapsed);
      duration.textContent = formatChatHookAudioTime(total);
    };
    const stopSmoothSync = () => {
      if (animationFrame) cancelAnimationFrame(animationFrame);
      animationFrame = 0;
      sync();
    };
    const smoothSync = () => {
      sync();
      if (!audio.paused && !audio.ended && audio.isConnected) {
        animationFrame = requestAnimationFrame(smoothSync);
      } else {
        animationFrame = 0;
      }
    };
    audio.addEventListener('play', () => {
      if (!animationFrame) animationFrame = requestAnimationFrame(smoothSync);
      sync();
    });
    ['loadedmetadata', 'durationchange', 'timeupdate']
      .forEach((type) => audio.addEventListener(type, sync));
    ['pause', 'ended', 'emptied'].forEach((type) => audio.addEventListener(type, stopSmoothSync));
    seek.addEventListener('input', () => {
      if (Number.isFinite(audio.duration) && audio.duration > 0) {
        audio.currentTime = (Number(seek.value) / 100) * audio.duration;
      }
      sync();
    });
    sync();
  });
}

function chatHookAvatarHtml(name, avatarUrl = '') {
  if (avatarUrl) return `<img src="${escapeHtml(avatarUrl)}" alt="" />`;
  return `<span>${escapeHtml(chatHookInitials(name))}</span>`;
}

function chatHookMessagePreview(message) {
  const text = String(message?.text || '').replace(/\s+/g, ' ').trim();
  if (text) return text.slice(0, 120);
  if (message?.hasImage || message?.imageUrl) return '📷 Imagem';
  if (message?.hasAudio || message?.audioUrl) return '🎵 Áudio';
  if (message?.hasVideo || message?.videoUrl) return '🎬 Vídeo';
  return 'Mensagem';
}

function chatHookMessagePermissions(message) {
  const ready = Boolean(message) && !message.pending && !message.failed && Number(message.id || 0) > 0;
  const currentUserId = Number(chatHookState?.user?.id || 0);
  const isAdmin = chatHookState?.user?.isAdmin === true;
  const own = ready && currentUserId > 0 && Number(message?.customerId || 0) === currentUserId;
  const hasAudio = Boolean(message?.hasAudio || message?.audioUrl);
  return {
    reply: ready,
    edit: ready && !hasAudio && (isAdmin || own),
    delete: ready && (isAdmin || own),
    pin: ready && !hasAudio && isAdmin && own && Boolean(String(message?.text || '').trim())
  };
}

function renderChatHookMessages(forceBottom = false) {
  const container = $('#chatHookMessages');
  if (!container) return;
  const wasNearBottom = container.scrollHeight - container.scrollTop - container.clientHeight < 64;
  const retentionDays = Math.max(1, Math.min(30, Number(chatHookState?.chat?.retentionDays || 7)));
  const cutoff = Date.now() - (retentionDays * 24 * 60 * 60 * 1000);
  const messages = [...chatHookMessagesById.values()]
    .filter((message) => {
      const createdAt = new Date(message.createdAt || '').getTime();
      return !Number.isFinite(createdAt) || createdAt >= cutoff;
    })
    .sort((a, b) => Number(a.id || 0) - Number(b.id || 0));
  if (!messages.length) {
    container.innerHTML = '<div class="chat-hook-empty">Nenhuma mensagem ainda. Comece a conversa.</div>';
    return;
  }

  container.innerHTML = messages.map((message) => {
    const safeName = escapeHtml(message.name || 'User');
    const safeText = escapeHtml(message.text || '').replace(/\n/g, '<br>');
    const currentUser = chatHookState?.user;
    const sameCustomer = Number(message.customerId || 0) > 0
      && Number(message.customerId || 0) === Number(currentUser?.id || 0);
    const sameAdminIdentity = currentUser?.isAdmin === true && message.isAdmin === true;
    const messageAvatarUrl = sameCustomer || sameAdminIdentity
      ? String(currentUser?.avatarUrl || '')
      : String(message.avatarUrl || '');
    const uploadState = message.pending
      ? '<span class="chat-hook-upload-spinner" aria-label="Enviando mídia"></span>'
      : message.failed
        ? '<span class="chat-hook-upload-failed">!</span>'
        : '';
    const image = message.imageUrl
      ? `<button class="chat-hook-message-image${message.pending ? ' is-uploading' : ''}${message.failed ? ' is-failed' : ''}" type="button"${message.pending ? ' disabled' : ` data-chat-image-url="${escapeHtml(message.imageUrl)}"`} title="${message.pending ? 'Enviando imagem' : 'Abrir imagem'}"><img src="${escapeHtml(message.imageUrl)}" alt="Imagem enviada por ${safeName}" />${uploadState}</button>`
      : '';
    const hasAudio = Boolean(message.audioUrl);
    const audio = hasAudio
      ? `<div class="chat-hook-message-audio${message.pending ? ' is-uploading' : ''}${message.failed ? ' is-failed' : ''}">
          <audio src="${escapeHtml(message.audioUrl)}" preload="metadata"></audio>
          <button class="chat-hook-audio-play" type="button" data-chat-audio-action="toggle" aria-label="Reproduzir áudio">▶</button>
          <div class="chat-hook-audio-track">
            <strong>Mensagem de voz</strong>
            <input type="range" min="0" max="100" step="0.1" value="0" data-chat-audio-seek aria-label="Posição do áudio" />
            <div class="chat-hook-audio-time"><span data-chat-audio-current>0:00</span><span data-chat-audio-duration>0:00</span></div>
          </div>
          ${uploadState}
        </div>`
      : '';
    const video = message.videoUrl
      ? `<div class="chat-hook-message-video${message.pending ? ' is-uploading' : ''}${message.failed ? ' is-failed' : ''}"><video src="${escapeHtml(message.videoUrl)}" controls playsinline preload="metadata" ${message.pending ? 'muted' : ''}></video>${uploadState}</div>`
      : '';
    const permissions = chatHookMessagePermissions(message);
    const reply = message.replyTo
      ? `<button class="chat-hook-reply-quote" type="button" data-chat-jump-message-id="${Number(message.replyTo.id || 0)}"><strong>${escapeHtml(message.replyTo.name || 'Usuário')}</strong><span>${escapeHtml(chatHookMessagePreview(message.replyTo))}</span></button>`
      : '';
    return `
      <article class="chat-hook-message ${message.isAdmin ? 'admin' : 'user'}${permissions.reply ? ' actionable' : ''}${hasAudio ? ' audio-message' : ''}" data-chat-message-id="${Number(message.id || 0)}">
        ${messageAvatarUrl
          ? `<button class="chat-hook-avatar" type="button" data-chat-image-url="${escapeHtml(messageAvatarUrl)}" aria-label="Abrir foto de ${safeName}">${chatHookAvatarHtml(message.name, messageAvatarUrl)}</button>`
          : `<div class="chat-hook-avatar">${chatHookAvatarHtml(message.name, '')}</div>`}
        <div class="chat-hook-message-body">
          <div class="chat-hook-message-head">
            <strong>${safeName}</strong>
            ${message.isAdmin ? '<span>ADMIN</span>' : ''}
            <time>${escapeHtml(formatChatHookTime(message.createdAt))}</time>
            ${message.editedAt ? '<small class="chat-hook-edited-label">editada</small>' : ''}
          </div>
          ${reply}
          ${safeText ? `<p>${safeText}</p>` : ''}
          ${image}
          ${audio}
          ${video}
        </div>
      </article>`;
  }).join('');
  initializeChatHookAudioPlayers(container);
  if (forceBottom || wasNearBottom) container.scrollTop = container.scrollHeight;
}

function renderChatHookCurrentUser() {
  const user = chatHookState?.user;
  const currentAvatar = $('#chatHookCurrentAvatar');
  const userKey = `${user?.id || ''}|${user?.name || ''}|${user?.avatarUrl || ''}|${user?.isAdmin === true}`;
  if (currentAvatar && currentAvatar.dataset.userKey !== userKey) {
    currentAvatar.dataset.userKey = userKey;
    currentAvatar.innerHTML = chatHookAvatarHtml(user?.name || 'Hook', user?.avatarUrl || '');
  }
  if (currentAvatar) {
    currentAvatar.dataset.chatImageUrl = String(user?.avatarUrl || '');
    currentAvatar.disabled = !user?.avatarUrl;
  }
  const avatarButton = $('#chatHookAvatarButton');
  if (avatarButton) avatarButton.classList.toggle('hidden', !user?.id);
  $('#chatHookAdminMenuButton')?.classList.toggle('hidden', user?.isAdmin !== true);
}

function resetChatHookAccountState() {
  chatHookAccountRevision += 1;
  chatHookState = null;
  chatHookMessagesById.clear();
  chatHookLastMessageId = 0;
  chatHookRevision = 0;
  chatHookClearedAt = '';
  chatAdminPassword = '';
  renderChatHookCurrentUser();
  renderChatHookControls();
  const messages = $('#chatHookMessages');
  if (messages) messages.innerHTML = '<div class="chat-hook-empty">Carregando a conta atual...</div>';
}

function chatHookCooldownRemaining() {
  if (chatHookState?.user?.isAdmin) return 0;
  const target = new Date(chatHookState?.limits?.nextAllowedAt || '').getTime();
  return Number.isFinite(target) ? Math.max(0, Math.ceil((target - Date.now()) / 1000)) : 0;
}

function renderChatHookControls() {
  const user = chatHookState?.user;
  const settings = chatHookState?.chat || {};
  const limits = chatHookState?.limits || {};
  const cooldown = chatHookCooldownRemaining();
  const authenticated = Boolean(user?.id);
  const exhausted = authenticated && !user?.isAdmin && limits.unlimited !== true && Number(limits.remainingToday || 0) <= 0;
  const closed = settings.open === false && !user?.isAdmin;
  const available = authenticated && !closed && !exhausted && cooldown <= 0 && !chatHookSending;
  const recordingVoice = chatHookVoiceRecorder?.active === true;
  const input = $('#chatHookMessageInput');
  const send = $('#chatHookSendButton');
  const imageButton = $('#chatHookImageButton');
  const mediaInput = $('#chatHookImageInput');
  const audioButton = $('#chatHookAudioButton');
  const emojiButton = $('#chatHookEmojiButton');
  if (input) {
    input.disabled = !available || recordingVoice;
    input.placeholder = !authenticated
      ? 'Ative sua licença para participar'
      : closed
      ? 'Chat fechado pelo administrador'
      : exhausted
        ? 'Limite diário atingido'
        : cooldown > 0
          ? `Aguarde ${cooldown}s para enviar novamente`
          : 'Escreva uma mensagem...';
  }
  if (send) {
    send.disabled = !available;
    send.textContent = chatHookSending ? 'Enviando...' : (cooldown > 0 ? `${cooldown}s` : 'Enviar');
  }
  if (imageButton) imageButton.disabled = !available || recordingVoice;
  if (audioButton) audioButton.disabled = !available || chatHookVoiceFinishing;
  if (mediaInput) {
    mediaInput.accept = 'image/png,image/jpeg,image/webp,image/gif';
    if (imageButton) imageButton.title = 'Enviar foto ou print';
  }
  if (emojiButton) emojiButton.disabled = !available || recordingVoice;
  $('#chatHookComposer')?.classList.toggle('is-recording-voice', recordingVoice || chatHookVoiceFinishing);
  $('#chatHookClosedNotice')?.classList.toggle('hidden', !closed);
  $('#chatHookComposer')?.classList.toggle('hidden', closed);
  const quota = $('#chatHookQuota');
  if (quota) quota.textContent = user?.isAdmin
    ? 'Administrador'
    : user?.id
      ? (limits.unlimited === true ? `${Number(limits.usedToday || 0)} hoje • ilimitado` : `${Number(limits.usedToday || 0)}/${Number(limits.dailyLimit || 10)} hoje`)
      : '--';
}

function renderHookTutorialCategory(category = hookTutorialCategory) {
  const cards = $('#hookTutorialCards');
  if (!cards) return;
  hookTutorialCategory = category === 'questions' ? 'questions' : 'tutorials';
  $$('[data-hook-tutorial-category]').forEach((button) => button.classList.toggle('active',
    button.dataset.hookTutorialCategory === hookTutorialCategory));
  const items = hookTutorialGroups[hookTutorialCategory] || [];
  const singular = hookTutorialCategory === 'questions' ? 'dúvida' : 'tutorial';
  cards.innerHTML = items.length ? items.map((item) => `
    <button class="hook-tutorial-card" type="button" data-tutorial-url="${escapeHtml(item.videoUrl || '')}">
      <img src="${escapeHtml(item.imageUrl || '')}" alt="${escapeHtml(item.title || singular)}" />
      <strong>${escapeHtml(item.title || `Assistir ${singular}`)}</strong>
    </button>`).join('') : `<p class="muted">Nenhum card de ${hookTutorialCategory === 'questions' ? 'dúvidas' : 'tutorial'} cadastrado ainda.</p>`;
}

async function openHookTutorialsModal() {
  const modal = $('#hookTutorialsModal');
  const cards = $('#hookTutorialCards');
  if (!modal || !cards) return;
  hookTutorialCategory = 'tutorials';
  modal.classList.remove('hidden');
  $$('[data-hook-tutorial-category]').forEach((button) => button.classList.toggle('active',
    button.dataset.hookTutorialCategory === 'tutorials'));
  cards.innerHTML = '<p class="muted">Carregando tutoriais...</p>';
  try {
    const result = await window.hookUpdateCenter.getHookTutorials();
    hookTutorialGroups = {
      tutorials: Array.isArray(result?.tutorials) ? result.tutorials : (Array.isArray(result?.items) ? result.items : []),
      questions: Array.isArray(result?.questions) ? result.questions : []
    };
    renderHookTutorialCategory('tutorials');
  } catch (error) {
    cards.innerHTML = `<p class="muted">${escapeHtml(friendlyError(error, 'Não foi possível carregar os tutoriais.'))}</p>`;
  }
}

function openChatHookAdminModal() {
  if (chatHookState?.user?.isAdmin !== true) return;
  const settings = chatHookState.chat || {};
  $('#chatHookAdminOpen').checked = settings.open !== false;
  $('#chatHookAdminDailyLimit').value = String(settings.dailyMessageLimit || 10);
  $('#chatHookAdminUnlimited').checked = settings.dailyMessageUnlimited === true;
  $('#chatHookAdminDailyLimit').disabled = settings.dailyMessageUnlimited === true;
  $('#chatHookAdminRetentionDays').value = String(settings.retentionDays || 7);
  $('#chatHookAdminModalStatus').textContent = '';
  $('#chatHookAdminModal').classList.remove('hidden');
}

function requestChatAdminPassword() {
  if (chatAdminPassword) return Promise.resolve(true);
  if (chatAdminPasswordResolver) return Promise.resolve(false);
  $('#chatAdminPasswordInput').value = '';
  $('#chatAdminPasswordStatus').textContent = '';
  $('#chatAdminPasswordModal').classList.remove('hidden');
  setTimeout(() => $('#chatAdminPasswordInput')?.focus(), 0);
  return new Promise((resolve) => { chatAdminPasswordResolver = resolve; });
}

function closeChatAdminPasswordModal(result = false) {
  $('#chatAdminPasswordModal')?.classList.add('hidden');
  const resolve = chatAdminPasswordResolver;
  chatAdminPasswordResolver = null;
  if (resolve) resolve(result);
}

async function confirmChatAdminPassword() {
  const password = String($('#chatAdminPasswordInput')?.value || '');
  const status = $('#chatAdminPasswordStatus');
  const button = $('#chatAdminPasswordConfirm');
  if (!password) { if (status) status.textContent = 'Digite a senha do painel.'; return; }
  if (button) button.disabled = true;
  try {
    await window.hookUpdateCenter.unlockChatAdmin({ adminPassword: password });
    chatAdminPassword = password;
    closeChatAdminPasswordModal(true);
  } catch (error) {
    if (status) status.textContent = friendlyError(error, 'Senha inválida.');
  } finally {
    if (button) button.disabled = false;
  }
}

function openChatReleaseNotesModal() {
  $('#chatReleaseNotesInput').value = String(chatHookState?.releaseNotes || chatHookState?.adminUpdate?.releaseNotes || state?.hookCenterLatest?.releaseNotes || '');
  $('#chatReleaseNotesStatus').textContent = '';
  $('#chatReleaseNotesModal').classList.remove('hidden');
}

function openChatPublishUpdateModal() {
  const update = chatHookState?.adminUpdate || {};
  const fields = {
    chatPublishVersion: update.version,
    chatPublishReleaseVersion: update.releaseVersion,
    chatPublishTitle: update.title,
    chatPublishYoutubeUrl: update.youtubeUrl,
    chatPublishWindowsUrl: update.windowsUrl,
    chatPublishMacosUrl: update.macosUrl,
    chatPublishWindowsExtensionUrl: update.windowsExtensionUrl,
    chatPublishMacosExtensionUrl: update.macosExtensionUrl,
    chatPublishTutorialUrl: update.tutorialUrl,
    chatPublishDescription: update.description,
    chatPublishReleaseNotes: update.releaseNotes
  };
  Object.entries(fields).forEach(([id, value]) => { if ($(`#${id}`)) $(`#${id}`).value = String(value || ''); });
  $('#chatPublishUpdateStatus').textContent = '';
  $('#chatPublishUpdateModal').classList.remove('hidden');
}

async function openChatAdminAction(action) {
  $('#chatHookAdminMenu')?.classList.add('hidden');
  if (!(await requestChatAdminPassword())) return;
  if (action === 'config') openChatHookAdminModal();
  else if (action === 'release-notes') openChatReleaseNotesModal();
  else if (action === 'publish-update') openChatPublishUpdateModal();
}

function closeChatHookAdminModal() {
  $('#chatHookAdminModal')?.classList.add('hidden');
}

async function saveChatHookAdminSettings() {
  const button = $('#chatHookAdminSaveButton');
  const status = $('#chatHookAdminModalStatus');
  if (button) button.disabled = true;
  try {
    const result = await window.hookUpdateCenter.updateChatAdminSettings({
      adminPassword: chatAdminPassword,
      open: $('#chatHookAdminOpen').checked,
      dailyMessageLimit: Number($('#chatHookAdminDailyLimit').value),
      dailyMessageUnlimited: $('#chatHookAdminUnlimited').checked,
      retentionDays: Number($('#chatHookAdminRetentionDays').value)
    });
    applyChatHookState(result, { full: true });
    closeChatHookAdminModal();
  } catch (error) {
    if (status) status.textContent = friendlyError(error, 'Não foi possível salvar as configurações.');
  } finally {
    if (button) button.disabled = false;
  }
}

async function clearChatHookFromAdminModal() {
  const confirmed = await confirmModal({ title: 'Limpar Chat Hook?', message: 'Todas as mensagens e mídias serão apagadas para todos.', type: 'warning', okText: 'Limpar' });
  if (!confirmed) return;
  try {
    const result = await window.hookUpdateCenter.clearChatAsAdmin({ adminPassword: chatAdminPassword });
    applyChatHookState(result, { full: true });
    $('#chatHookAdminModalStatus').textContent = 'Chat limpo.';
  } catch (error) {
    $('#chatHookAdminModalStatus').textContent = friendlyError(error, 'Não foi possível limpar o chat.');
  }
}

async function saveChatReleaseNotesFromModal() {
  const status = $('#chatReleaseNotesStatus');
  try {
    const result = await window.hookUpdateCenter.saveChatReleaseNotes({ adminPassword: chatAdminPassword, releaseNotes: $('#chatReleaseNotesInput').value });
    applyChatHookState(result, { full: true });
    $('#chatReleaseNotesModal').classList.add('hidden');
  } catch (error) {
    if (status) status.textContent = friendlyError(error, 'Não foi possível salvar as Release Notes.');
  }
}

async function publishUpdateFromChatModal() {
  const status = $('#chatPublishUpdateStatus');
  const button = $('#chatPublishUpdateSave');
  if (button) button.disabled = true;
  try {
    await window.hookUpdateCenter.publishUpdateFromHookCenter({
      adminPassword: chatAdminPassword,
      update: {
        version: $('#chatPublishVersion').value,
        releaseVersion: $('#chatPublishReleaseVersion').value,
        title: $('#chatPublishTitle').value,
        youtubeUrl: $('#chatPublishYoutubeUrl').value,
        windowsUrl: $('#chatPublishWindowsUrl').value,
        macosUrl: $('#chatPublishMacosUrl').value,
        windowsExtensionUrl: $('#chatPublishWindowsExtensionUrl').value,
        macosExtensionUrl: $('#chatPublishMacosExtensionUrl').value,
        tutorialUrl: $('#chatPublishTutorialUrl').value,
        description: $('#chatPublishDescription').value,
        releaseNotes: $('#chatPublishReleaseNotes').value
      }
    });
    $('#chatPublishUpdateModal').classList.add('hidden');
    await window.hookUpdateCenter.checkUpdates().catch(() => null);
    showModal({ title: 'Atualização publicada', message: 'A atualização foi publicada com sucesso.', type: 'success' });
  } catch (error) {
    if (status) status.textContent = friendlyError(error, 'Não foi possível publicar a atualização.');
  } finally {
    if (button) button.disabled = false;
  }
}

function applyChatHookState(next, { full = false } = {}) {
  if (!next?.ok) return;
  const previousAvatarUrl = String(chatHookState?.user?.avatarUrl || '');
  const nextAvatarUrl = String(next.user?.avatarUrl || '');
  const avatarChanged = previousAvatarUrl !== nextAvatarUrl;
  const nextRevision = Math.max(0, Number(next.chat?.revision || 0));
  const nextClearedAt = String(next.chat?.clearedAt || '');
  const resetMessages = full;
  if (resetMessages) {
    chatHookMessagesById.clear();
    chatHookLastMessageId = 0;
  }
  chatHookRevision = nextRevision;
  chatHookClearedAt = nextClearedAt;
  chatHookState = next;
  let messagesChanged = resetMessages || avatarChanged;
  for (const message of (next.messages || [])) {
    const id = Number(message.id || 0);
    if (!id) continue;
    if (!chatHookMessagesById.has(id)) messagesChanged = true;
    chatHookMessagesById.set(id, message);
    chatHookLastMessageId = Math.max(chatHookLastMessageId, id);
  }
  const retentionDays = Math.max(1, Math.min(30, Number(next.chat?.retentionDays || 7)));
  const cutoff = Date.now() - (retentionDays * 24 * 60 * 60 * 1000);
  for (const [id, message] of chatHookMessagesById.entries()) {
    const createdAt = new Date(message.createdAt || '').getTime();
    if (Number.isFinite(createdAt) && createdAt < cutoff) {
      chatHookMessagesById.delete(id);
      messagesChanged = true;
    }
  }

  const pinned = $('#chatHookPinned');
  const pinnedText = String(next.chat?.pinnedMessage || '').trim();
  if (pinned) pinned.classList.toggle('hidden', !pinnedText);
  if ($('#chatHookPinnedText')) $('#chatHookPinnedText').textContent = pinnedText;
  const unpinButton = $('#chatHookUnpinButton');
  if (unpinButton) unpinButton.classList.toggle('hidden', !pinnedText || next.user?.isAdmin !== true);
  if ($('#chatHookConnectionStatus')) {
    const onlineCount = Math.max(0, Number(next.presence?.onlineCount || 0));
    $('#chatHookConnectionStatus').textContent = `${next.chat?.open === false ? 'Somente administradores' : 'Ao vivo'} · ${onlineCount} online`;
  }
  renderChatHookCurrentUser();
  const customerNameInput = $('#chatCustomerNameInput');
  if (customerNameInput && document.activeElement !== customerNameInput) {
    customerNameInput.value = String(next.user?.name || '');
  }
  if (messagesChanged) renderChatHookMessages(full);
  if (chatHookReplyingMessageId && !chatHookMessagesById.has(chatHookReplyingMessageId)) clearChatHookReply();
  renderChatHookControls();
  if ($('#chatHookStatus')?.dataset.kind === 'connection') $('#chatHookStatus').textContent = '';
}

async function refreshChatHook(forceFull = false) {
  if (!isChatHookHomeVisible() || chatHookPollInFlight) return;
  const accountRevision = chatHookAccountRevision;
  chatHookPollInFlight = true;
  chatHookLastPollAt = Date.now();
  try {
    const afterId = forceFull ? 0 : chatHookLastMessageId;
    const result = await window.hookUpdateCenter.getChatState(afterId);
    if (accountRevision !== chatHookAccountRevision) return;
    const serverRevision = Math.max(0, Number(result?.chat?.revision || 0));
    if (!forceFull && chatHookRevision && serverRevision !== chatHookRevision) {
      chatHookPollInFlight = false;
      await refreshChatHook(true);
      return;
    }
    applyChatHookState(result, { full: forceFull || !chatHookState });
  } catch (error) {
    if (accountRevision !== chatHookAccountRevision) return;
    const status = $('#chatHookStatus');
    if (status) {
      status.dataset.kind = 'connection';
      status.textContent = friendlyError(error, 'Não foi possível conectar ao Chat Hook.');
    }
    if ($('#chatHookConnectionStatus')) $('#chatHookConnectionStatus').textContent = 'Desconectado';
    if (!chatHookState) {
      const messages = $('#chatHookMessages');
      if (messages) messages.innerHTML = '<div class="chat-hook-empty">Ative sua licença e conecte-se à internet para usar o chat.</div>';
      renderChatHookControls();
    }
  } finally {
    chatHookPollInFlight = false;
  }
}

function startChatHookPolling() {
  if (chatHookPollTimer) return;
  chatHookPollTimer = window.setInterval(() => {
    if (Date.now() - chatHookLastPollAt >= 3000) refreshChatHook(false).catch(() => {});
    renderChatHookControls();
  }, 1000);
}

function readChatHookFile(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onerror = () => reject(new Error('Não foi possível ler a mídia escolhida.'));
    reader.onload = () => {
      const dataUrl = String(reader.result || '');
      const base64 = dataUrl.includes(',') ? dataUrl.slice(dataUrl.indexOf(',') + 1) : '';
      if (!base64) return reject(new Error('A mídia escolhida é inválida.'));
      resolve({ mimeType: file.type, base64, dataUrl, name: file.name || 'mídia' });
    };
    reader.readAsDataURL(file);
  });
}

async function readChatHookImage(file, maxBytes) {
  const allowed = ['image/png', 'image/jpeg', 'image/webp', 'image/gif'];
  if (!file || !allowed.includes(String(file.type || '').toLowerCase())) {
    throw new Error('Escolha uma imagem PNG, JPG, WEBP ou GIF.');
  }
  if (file.size > maxBytes) {
    throw new Error(`A imagem deve ter no máximo ${Math.floor(maxBytes / 1024 / 1024)} MB.`);
  }
  return { ...(await readChatHookFile(file)), kind: 'image' };
}

function loadChatHookImage(url) {
  return new Promise((resolve, reject) => {
    const image = new Image();
    image.onload = () => resolve(image);
    image.onerror = () => reject(new Error('Não foi possível preparar essa imagem.'));
    image.src = url;
  });
}

async function prepareChatHookAvatar(file) {
  if (!file || !String(file.type || '').toLowerCase().startsWith('image/')) {
    throw new Error('Escolha uma imagem válida.');
  }
  const sourceUrl = URL.createObjectURL(file);
  try {
    const image = await loadChatHookImage(sourceUrl);
    let width = image.naturalWidth || image.width;
    let height = image.naturalHeight || image.height;
    const maxSide = 720;
    const scale = Math.min(1, maxSide / Math.max(width, height));
    width = Math.max(1, Math.round(width * scale));
    height = Math.max(1, Math.round(height * scale));
    const canvas = document.createElement('canvas');
    canvas.width = width;
    canvas.height = height;
    const context = canvas.getContext('2d', { alpha: false });
    if (!context) throw new Error('Não foi possível preparar essa imagem.');
    context.fillStyle = '#ffffff';
    context.fillRect(0, 0, width, height);
    context.drawImage(image, 0, 0, width, height);
    let quality = 0.86;
    let dataUrl = canvas.toDataURL('image/jpeg', quality);
    const targetBytes = 700 * 1024;
    while ((dataUrl.length * 0.75) > targetBytes && quality > 0.46) {
      quality -= 0.08;
      dataUrl = canvas.toDataURL('image/jpeg', quality);
    }
    const base64 = dataUrl.split(',')[1] || '';
    if (!base64) throw new Error('A imagem escolhida é inválida.');
    return { kind: 'image', mimeType: 'image/jpeg', base64, dataUrl, name: file.name || 'foto.jpg' };
  } finally {
    URL.revokeObjectURL(sourceUrl);
  }
}

async function readChatHookMedia(file) {
  const mimeType = String(file?.type || '').toLowerCase();
  const imageTypes = ['image/png', 'image/jpeg', 'image/webp', 'image/gif'];
  if (imageTypes.includes(mimeType)) {
    if (file.size > 6 * 1024 * 1024) throw new Error('A imagem deve ter no máximo 6 MB.');
    return { ...(await readChatHookFile(file)), kind: 'image' };
  }
  throw new Error('Escolha uma imagem PNG, JPG, WEBP ou GIF.');
}

function clearChatHookSelectedMedia() {
  chatHookSelectedMedia = null;
  $('#chatHookImagePreview')?.classList.add('hidden');
  const imagePreview = $('#chatHookImagePreviewImage');
  if (imagePreview) {
    imagePreview.removeAttribute('src');
    imagePreview.classList.remove('hidden');
  }
  const audioPreview = $('#chatHookAudioPreview');
  if (audioPreview) {
    audioPreview.pause();
    audioPreview.removeAttribute('src');
    audioPreview.classList.add('hidden');
  }
  const input = $('#chatHookImageInput');
  if (input) input.value = '';
}

function formatChatHookVoiceTime(seconds) {
  const safe = Math.max(0, Math.floor(Number(seconds) || 0));
  return `${Math.floor(safe / 60)}:${String(safe % 60).padStart(2, '0')}`;
}

function stopChatHookVoiceTimer() {
  if (chatHookVoiceTimer) clearInterval(chatHookVoiceTimer);
  chatHookVoiceTimer = 0;
}

function updateChatHookVoiceTimer() {
  const timer = $('#chatHookVoiceTimer');
  const elapsed = chatHookVoiceRecorder?.elapsedSeconds?.() || 0;
  if (timer) timer.textContent = formatChatHookVoiceTime(elapsed);
  if (elapsed >= 60 && !chatHookVoiceFinishing) finishChatHookVoiceRecording(true);
}

async function startChatHookVoiceRecording() {
  if (chatHookSending || chatHookVoiceRecorder?.active || chatHookVoiceFinishing) return;
  const Recorder = window.VSHookVoiceRecorder;
  if (typeof Recorder !== 'function') {
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = 'O gravador de voz não foi carregado.';
    return;
  }
  clearChatHookSelectedMedia();
  const recorder = new Recorder();
  chatHookVoiceRecorder = recorder;
  try {
    await recorder.start();
    $('#chatHookVoiceRecording')?.classList.remove('hidden');
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = '';
    updateChatHookVoiceTimer();
    stopChatHookVoiceTimer();
    chatHookVoiceTimer = setInterval(updateChatHookVoiceTimer, 250);
    renderChatHookControls();
  } catch (error) {
    recorder.cancel();
    chatHookVoiceRecorder = null;
    $('#chatHookVoiceRecording')?.classList.add('hidden');
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = error.message;
    renderChatHookControls();
  }
}

function cancelChatHookVoiceRecording() {
  stopChatHookVoiceTimer();
  chatHookVoiceRecorder?.cancel?.();
  chatHookVoiceRecorder = null;
  chatHookVoiceFinishing = false;
  $('#chatHookVoiceRecording')?.classList.add('hidden');
  if ($('#chatHookVoiceTimer')) $('#chatHookVoiceTimer').textContent = '0:00';
  renderChatHookControls();
}

async function finishChatHookVoiceRecording(sendImmediately = true) {
  if (!chatHookVoiceRecorder?.active || chatHookVoiceFinishing) return;
  const recorder = chatHookVoiceRecorder;
  chatHookVoiceFinishing = true;
  stopChatHookVoiceTimer();
  renderChatHookControls();
  try {
    chatHookSelectedMedia = await recorder.stop();
    chatHookVoiceRecorder = null;
    chatHookVoiceFinishing = false;
    $('#chatHookVoiceRecording')?.classList.add('hidden');
    if ($('#chatHookVoiceTimer')) $('#chatHookVoiceTimer').textContent = '0:00';
    renderChatHookControls();
    if (sendImmediately) await sendChatHookMessage();
  } catch (error) {
    recorder.cancel();
    chatHookVoiceRecorder = null;
    chatHookVoiceFinishing = false;
    $('#chatHookVoiceRecording')?.classList.add('hidden');
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = error.message;
    renderChatHookControls();
  }
}

async function sendChatHookMessage() {
  if (chatHookSending) return;
  const input = $('#chatHookMessageInput');
  const text = String(input?.value || '').trim();
  if (!text && !chatHookSelectedMedia) {
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = 'Digite uma mensagem ou escolha uma mídia.';
    return;
  }
  const selectedMedia = chatHookSelectedMedia ? { ...chatHookSelectedMedia } : null;
  const replyToMessageId = chatHookMessagesById.has(chatHookReplyingMessageId) ? chatHookReplyingMessageId : 0;
  const replyTo = replyToMessageId ? chatHookMessagesById.get(replyToMessageId) : null;
  const optimisticId = selectedMedia ? Date.now() * 1000 + Math.floor(Math.random() * 1000) : 0;
  if (optimisticId) {
    const user = chatHookState?.user || {};
    chatHookMessagesById.set(optimisticId, {
      id: optimisticId,
      customerId: user.id || null,
      name: user.name || 'User',
      isAdmin: user.isAdmin === true,
      text,
      imageUrl: selectedMedia.kind === 'image' ? selectedMedia.dataUrl : '',
      audioUrl: selectedMedia.kind === 'audio' ? selectedMedia.dataUrl : '',
      replyTo: replyTo ? {
        id: Number(replyTo.id), name: replyTo.name || 'Usuário', isAdmin: replyTo.isAdmin === true,
        text: replyTo.text || '', hasImage: Boolean(replyTo.imageUrl), hasAudio: Boolean(replyTo.audioUrl), hasVideo: Boolean(replyTo.videoUrl)
      } : null,
      avatarUrl: user.avatarUrl || '',
      createdAt: new Date().toISOString(),
      pending: true
    });
    if (input) input.value = '';
    clearChatHookSelectedMedia();
    renderChatHookMessages(true);
  }
  chatHookSending = true;
  renderChatHookControls();
  try {
    const result = await window.hookUpdateCenter.sendChatMessage({
      text,
      replyToMessageId,
      image: selectedMedia?.kind === 'image' ? { mimeType: selectedMedia.mimeType, base64: selectedMedia.base64 } : null,
      audio: selectedMedia?.kind === 'audio' ? {
        mimeType: selectedMedia.mimeType,
        base64: selectedMedia.base64,
        durationSeconds: selectedMedia.durationSeconds || 0
      } : null
    });
    if (optimisticId) chatHookMessagesById.delete(optimisticId);
    if (input) input.value = '';
    clearChatHookSelectedMedia();
    clearChatHookReply();
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = '';
    applyChatHookState(result, { full: false });
    renderChatHookMessages(true);
  } catch (error) {
    if (optimisticId && chatHookMessagesById.has(optimisticId)) {
      chatHookMessagesById.set(optimisticId, {
        ...chatHookMessagesById.get(optimisticId),
        pending: false,
        failed: true
      });
      renderChatHookMessages(true);
    }
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = friendlyError(error, 'Não foi possível enviar a mensagem.');
    await refreshChatHook(false).catch(() => {});
  } finally {
    chatHookSending = false;
    renderChatHookControls();
  }
}

async function setChatHookPinnedMessage(messageId, button = null) {
  if (chatHookState?.user?.isAdmin !== true) return;
  if (button) button.disabled = true;
  try {
    const result = await window.hookUpdateCenter.setChatPinnedMessage({ messageId });
    applyChatHookState(result, { full: true });
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = Number(messageId) > 0 && Number(result?.chat?.pinnedMessageId || 0) > 0
      ? 'Mensagem fixada no topo.'
      : 'Mensagem desafixada.';
  } catch (error) {
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = friendlyError(error, 'Não foi possível alterar a mensagem fixada.');
  } finally {
    if (button?.isConnected) button.disabled = false;
  }
}

function clearChatHookReply() {
  chatHookReplyingMessageId = 0;
  $('#chatHookReplyPreview')?.classList.add('hidden');
}

function replyToChatHookMessage(messageId) {
  const message = chatHookMessagesById.get(Math.floor(Number(messageId)));
  if (!chatHookMessagePermissions(message).reply) return;
  chatHookReplyingMessageId = Number(message.id);
  if ($('#chatHookReplyName')) $('#chatHookReplyName').textContent = String(message.name || 'Usuário');
  if ($('#chatHookReplyText')) $('#chatHookReplyText').textContent = chatHookMessagePreview(message);
  $('#chatHookReplyPreview')?.classList.remove('hidden');
  closeChatHookMessageActions();
  $('#chatHookMessageInput')?.focus();
}

function closeChatHookMessageActions() {
  chatHookActionMessageId = 0;
  $('#chatHookMessageActionsModal')?.classList.add('hidden');
}

function openChatHookMessageActions(messageId) {
  const message = chatHookMessagesById.get(Math.floor(Number(messageId)));
  const permissions = chatHookMessagePermissions(message);
  if (!permissions.reply) return;
  chatHookActionMessageId = Number(message.id);
  if ($('#chatHookMessageActionsTitle')) $('#chatHookMessageActionsTitle').textContent = 'Opções da mensagem';
  if ($('#chatHookActionMessageName')) $('#chatHookActionMessageName').textContent = String(message.name || 'Usuário');
  if ($('#chatHookActionMessageText')) $('#chatHookActionMessageText').textContent = chatHookMessagePreview(message);
  const buttons = $('#chatHookMessageActionButtons');
  buttons?.classList.remove('hidden');
  const setActionVisible = (action, visible) => buttons?.querySelector(`[data-chat-message-action="${action}"]`)?.classList.toggle('hidden', !visible);
  setActionVisible('reply', permissions.reply);
  setActionVisible('edit', permissions.edit);
  setActionVisible('delete', permissions.delete);
  setActionVisible('pin', permissions.pin);
  const pinButton = buttons?.querySelector('[data-chat-message-action="pin"]');
  if (pinButton) pinButton.textContent = Number(chatHookState?.chat?.pinnedMessageId || 0) === Number(message.id)
    ? 'Desafixar mensagem'
    : 'Fixar mensagem';
  $('#chatHookDeleteConfirmButtons')?.classList.add('hidden');
  $('#chatHookMessageActionsModal')?.classList.remove('hidden');
}

function openPinnedChatHookActions() {
  const messageId = Number(chatHookState?.chat?.pinnedMessageId || 0);
  if (chatHookState?.user?.isAdmin !== true || messageId < 1) return;
  if (chatHookMessagesById.has(messageId)) {
    openChatHookMessageActions(messageId);
    return;
  }
  chatHookActionMessageId = messageId;
  if ($('#chatHookMessageActionsTitle')) $('#chatHookMessageActionsTitle').textContent = 'Mensagem fixada';
  if ($('#chatHookActionMessageName')) $('#chatHookActionMessageName').textContent = String(chatHookState?.user?.name || 'VS Hook');
  if ($('#chatHookActionMessageText')) $('#chatHookActionMessageText').textContent = String(chatHookState?.chat?.pinnedMessage || '');
  const buttons = $('#chatHookMessageActionButtons');
  buttons?.classList.remove('hidden');
  buttons?.querySelectorAll('[data-chat-message-action]').forEach((button) => {
    button.classList.toggle('hidden', button.dataset.chatMessageAction !== 'pin');
  });
  const pinButton = buttons?.querySelector('[data-chat-message-action="pin"]');
  if (pinButton) pinButton.textContent = 'Desafixar mensagem';
  $('#chatHookDeleteConfirmButtons')?.classList.add('hidden');
  $('#chatHookMessageActionsModal')?.classList.remove('hidden');
}

function requestChatHookMessageDelete() {
  if (!chatHookMessagePermissions(chatHookMessagesById.get(chatHookActionMessageId)).delete) return;
  if ($('#chatHookMessageActionsTitle')) $('#chatHookMessageActionsTitle').textContent = 'Apagar mensagem?';
  $('#chatHookMessageActionButtons')?.classList.add('hidden');
  $('#chatHookDeleteConfirmButtons')?.classList.remove('hidden');
}

async function deleteChatHookMessage(messageId, button = null) {
  const normalizedId = Math.floor(Number(messageId));
  if (!Number.isInteger(normalizedId) || normalizedId < 1) return;
  if (!chatHookMessagePermissions(chatHookMessagesById.get(normalizedId)).delete) return;
  if (button) button.disabled = true;
  try {
    const result = await window.hookUpdateCenter.deleteChatMessage({ messageId: normalizedId });
    closeChatHookMessageActions();
    applyChatHookState(result, { full: true });
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = 'Mensagem apagada.';
  } catch (error) {
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = friendlyError(error, 'Não foi possível apagar a mensagem.');
  } finally {
    if (button?.isConnected) button.disabled = false;
  }
}

function closeChatHookEditModal() {
  chatHookEditingMessageId = 0;
  $('#chatHookEditModal')?.classList.add('hidden');
  if ($('#chatHookEditStatus')) $('#chatHookEditStatus').textContent = '';
}

function editChatHookMessage(messageId) {
  const normalizedId = Math.floor(Number(messageId));
  if (!Number.isInteger(normalizedId) || normalizedId < 1) return;
  const message = chatHookMessagesById.get(normalizedId);
  if (!chatHookMessagePermissions(message).edit) return;
  chatHookEditingMessageId = normalizedId;
  if ($('#chatHookEditInput')) $('#chatHookEditInput').value = String(message.text || '');
  if ($('#chatHookEditStatus')) $('#chatHookEditStatus').textContent = '';
  closeChatHookMessageActions();
  $('#chatHookEditModal')?.classList.remove('hidden');
  setTimeout(() => $('#chatHookEditInput')?.focus(), 0);
}

async function saveChatHookEditedMessage() {
  if (chatHookEditingMessageId < 1 || !chatHookMessagePermissions(chatHookMessagesById.get(chatHookEditingMessageId)).edit) return;
  const editedText = String($('#chatHookEditInput')?.value || '');
  const status = $('#chatHookEditStatus');
  const button = $('#chatHookEditSave');
  if (editedText.length > 1000) {
    if (status) status.textContent = 'A mensagem pode ter no máximo 1000 caracteres.';
    return;
  }
  if (button) button.disabled = true;
  try {
    const result = await window.hookUpdateCenter.editChatMessage({ messageId: chatHookEditingMessageId, text: editedText });
    applyChatHookState(result, { full: true });
    closeChatHookEditModal();
    if ($('#chatHookStatus')) $('#chatHookStatus').textContent = 'Mensagem editada.';
  } catch (error) {
    if (status) status.textContent = friendlyError(error, 'Não foi possível editar a mensagem.');
  } finally {
    if (button) button.disabled = false;
  }
}

function setupChatHook() {
  $('#chatHookAdminMenuButton')?.addEventListener('click', (event) => {
    event.stopPropagation();
    $('#chatHookAdminMenu')?.classList.toggle('hidden');
  });
  $('#chatHookAdminMenu')?.addEventListener('click', (event) => {
    const action = event.target.closest('[data-chat-admin-action]')?.dataset.chatAdminAction;
    if (action) openChatAdminAction(action);
  });
  document.addEventListener('pointerdown', (event) => {
    const menu = $('#chatHookAdminMenu');
    const button = $('#chatHookAdminMenuButton');
    if (!menu || menu.classList.contains('hidden') || event.target === button || menu.contains(event.target)) return;
    menu.classList.add('hidden');
  });
  document.addEventListener('pointerdown', (event) => {
    const menu = $('#chatHookAvatarMenu');
    const button = $('#chatHookAvatarButton');
    if (!menu || menu.classList.contains('hidden') || event.target === button || menu.contains(event.target)) return;
    menu.classList.add('hidden');
  });
  $('#chatAdminPasswordConfirm')?.addEventListener('click', confirmChatAdminPassword);
  $('#chatAdminPasswordCancel')?.addEventListener('click', () => closeChatAdminPasswordModal(false));
  $('#chatAdminPasswordInput')?.addEventListener('keydown', (event) => { if (event.key === 'Enter') confirmChatAdminPassword(); });
  $('#chatHookAdminCancelButton')?.addEventListener('click', closeChatHookAdminModal);
  $('#chatHookAdminSaveButton')?.addEventListener('click', saveChatHookAdminSettings);
  $('#chatHookAdminClearButton')?.addEventListener('click', clearChatHookFromAdminModal);
  $('#chatHookEditCancel')?.addEventListener('click', closeChatHookEditModal);
  $('#chatHookEditSave')?.addEventListener('click', saveChatHookEditedMessage);
  $('#chatHookCancelReply')?.addEventListener('click', clearChatHookReply);
  $('#chatHookMessageActionsCancel')?.addEventListener('click', closeChatHookMessageActions);
  const messageActionsModal = $('#chatHookMessageActionsModal');
  messageActionsModal?.addEventListener('click', (event) => {
    if (event.target === messageActionsModal) return closeChatHookMessageActions();
    const action = event.target.closest('[data-chat-message-action]')?.dataset.chatMessageAction;
    const messageId = chatHookActionMessageId;
    if (!action || !messageId) return;
    if (action === 'reply') replyToChatHookMessage(messageId);
    else if (action === 'edit') editChatHookMessage(messageId);
    else if (action === 'pin') {
      closeChatHookMessageActions();
      setChatHookPinnedMessage(messageId);
    } else if (action === 'delete') requestChatHookMessageDelete();
    else if (action === 'cancel-delete') openChatHookMessageActions(messageId);
    else if (action === 'confirm-delete') deleteChatHookMessage(messageId, event.target.closest('button'));
  });
  const editModal = $('#chatHookEditModal');
  editModal?.addEventListener('click', (event) => { if (event.target === editModal) closeChatHookEditModal(); });
  $('#chatHookAdminUnlimited')?.addEventListener('change', (event) => {
    $('#chatHookAdminDailyLimit').disabled = event.target.checked;
  });
  $('#chatReleaseNotesCancel')?.addEventListener('click', () => $('#chatReleaseNotesModal')?.classList.add('hidden'));
  $('#chatReleaseNotesSave')?.addEventListener('click', saveChatReleaseNotesFromModal);
  $('#chatPublishUpdateCancel')?.addEventListener('click', () => $('#chatPublishUpdateModal')?.classList.add('hidden'));
  $('#chatPublishUpdateSave')?.addEventListener('click', publishUpdateFromChatModal);
  const sendWithEnter = $('#chatHookSendWithEnter');
  if (sendWithEnter) {
    sendWithEnter.checked = localStorage.getItem('chatHookSendWithEnter') === '1';
    sendWithEnter.addEventListener('change', () => {
      localStorage.setItem('chatHookSendWithEnter', sendWithEnter.checked ? '1' : '0');
    });
  }
  $('#saveChatCustomerNameButton')?.addEventListener('click', async () => {
    const input = $('#chatCustomerNameInput');
    const button = $('#saveChatCustomerNameButton');
    const message = $('#chatCustomerNameMessage');
    const name = String(input?.value || '').replace(/\s+/g, ' ').trim();
    if (!name) {
      if (message) message.textContent = 'Digite seu nome.';
      input?.focus();
      return;
    }
    if (button) {
      button.disabled = true;
      button.textContent = 'Salvando...';
    }
    try {
      const result = await window.hookUpdateCenter.updateChatProfile({ name });
      applyChatHookState(result, { full: true });
      if (message) message.textContent = 'Nome atualizado.';
    } catch (error) {
      if (message) message.textContent = friendlyError(error, 'Não foi possível atualizar seu nome.');
    } finally {
      if (button) {
        button.disabled = false;
        button.textContent = 'Salvar meu nome';
      }
    }
  });
  const picker = $('#chatHookEmojiPicker');
  if (picker) {
    picker.addEventListener('emoji-click', (event) => {
      const input = $('#chatHookMessageInput');
      const emoji = String(event.detail?.unicode || '');
      if (!emoji || !input) return;
      const start = Number.isFinite(input.selectionStart) ? input.selectionStart : input.value.length;
      const end = Number.isFinite(input.selectionEnd) ? input.selectionEnd : start;
      input.setRangeText(emoji, start, end, 'end');
      input.focus();
      picker.classList.add('hidden');
    });
  }
  const emojiButton = $('#chatHookEmojiButton');
  emojiButton?.addEventListener('click', (event) => {
    event.stopPropagation();
    picker?.classList.toggle('hidden');
  });
  document.addEventListener('pointerdown', (event) => {
    if (!picker || picker.classList.contains('hidden')) return;
    if (event.target === emojiButton || event.target === picker || picker.contains(event.target)) return;
    picker.classList.add('hidden');
  });
  $('#chatHookImageButton')?.addEventListener('click', () => $('#chatHookImageInput')?.click());
  $('#chatHookImageInput')?.addEventListener('change', async (event) => {
    try {
      chatHookSelectedMedia = await readChatHookMedia(event.target.files?.[0]);
      const imagePreview = $('#chatHookImagePreviewImage');
      const audioPreview = $('#chatHookAudioPreview');
      if (chatHookSelectedMedia.kind === 'audio') {
        if (imagePreview) imagePreview.classList.add('hidden');
        if (audioPreview) {
          audioPreview.src = chatHookSelectedMedia.dataUrl;
          audioPreview.classList.remove('hidden');
        }
      } else {
        if (imagePreview) {
          imagePreview.src = chatHookSelectedMedia.dataUrl;
          imagePreview.classList.remove('hidden');
        }
        if (audioPreview) audioPreview.classList.add('hidden');
      }
      $('#chatHookImagePreview')?.classList.remove('hidden');
      if ($('#chatHookStatus')) $('#chatHookStatus').textContent = '';
    } catch (error) {
      clearChatHookSelectedMedia();
      if ($('#chatHookStatus')) $('#chatHookStatus').textContent = error.message;
    }
  });
  $('#chatHookAudioButton')?.addEventListener('click', startChatHookVoiceRecording);
  $('#chatHookVoiceCancel')?.addEventListener('click', cancelChatHookVoiceRecording);
  $('#chatHookVoiceSend')?.addEventListener('click', () => finishChatHookVoiceRecording(true));
  $('#chatHookRemoveImageButton')?.addEventListener('click', clearChatHookSelectedMedia);
  $('#chatHookSendButton')?.addEventListener('click', sendChatHookMessage);
  $('#chatHookMessageInput')?.addEventListener('keydown', (event) => {
    if (event.key !== 'Enter' || event.isComposing) return;
    const sendOnPlainEnter = sendWithEnter?.checked === true &&
      !event.shiftKey && !event.ctrlKey && !event.metaKey && !event.altKey;
    const sendOnShortcut = (event.ctrlKey || event.metaKey) && !event.shiftKey;
    if (sendOnPlainEnter || sendOnShortcut) {
      event.preventDefault();
      sendChatHookMessage();
    }
  });
  const chatMessages = $('#chatHookMessages');
  const cancelChatMessageHold = () => {
    if (chatHookMessageHoldTimer) clearTimeout(chatHookMessageHoldTimer);
    chatHookMessageHoldTimer = 0;
    chatHookMessageHoldStart = null;
  };
  chatMessages?.addEventListener('pointerdown', (event) => {
    if (event.pointerType === 'mouse' && event.button !== 0) return;
    if (event.target.closest('button, input, audio')) return;
    const article = event.target.closest('[data-chat-message-id]');
    const messageId = Number(article?.dataset.chatMessageId || 0);
    if (!chatHookMessagePermissions(chatHookMessagesById.get(messageId)).reply) return;
    cancelChatMessageHold();
    chatHookMessageHoldStart = { x: event.clientX, y: event.clientY, messageId };
    chatHookMessageHoldTimer = window.setTimeout(() => {
      const heldMessageId = chatHookMessageHoldStart?.messageId || 0;
      chatHookMessageHoldTimer = 0;
      chatHookMessageHoldStart = null;
      if (!heldMessageId) return;
      chatHookSuppressClickUntil = Date.now() + 700;
      openChatHookMessageActions(heldMessageId);
    }, 520);
  });
  chatMessages?.addEventListener('pointermove', (event) => {
    if (!chatHookMessageHoldStart) return;
    if (Math.hypot(event.clientX - chatHookMessageHoldStart.x, event.clientY - chatHookMessageHoldStart.y) > 12) cancelChatMessageHold();
  });
  ['pointerup', 'pointercancel', 'pointerleave'].forEach((type) => chatMessages?.addEventListener(type, cancelChatMessageHold));
  chatMessages?.addEventListener('contextmenu', (event) => {
    const article = event.target.closest('[data-chat-message-id]');
    const messageId = Number(article?.dataset.chatMessageId || 0);
    if (!messageId || !chatHookMessagePermissions(chatHookMessagesById.get(messageId)).reply) return;
    event.preventDefault();
    cancelChatMessageHold();
    openChatHookMessageActions(messageId);
  });
  chatMessages?.addEventListener('click', (event) => {
    if (Date.now() < chatHookSuppressClickUntil) {
      event.preventDefault();
      event.stopPropagation();
      return;
    }
    const audioAction = event.target.closest('[data-chat-audio-action]');
    if (audioAction) {
      const player = audioAction.closest('.chat-hook-message-audio');
      const audio = player?.querySelector('audio');
      if (!audio) return;
      if (audioAction.dataset.chatAudioAction === 'toggle') {
        if (audio.paused) {
          chatMessages.querySelectorAll('.chat-hook-message-audio audio').forEach((candidate) => {
            if (candidate !== audio) candidate.pause();
          });
          audio.play().catch(() => {});
        } else {
          audio.pause();
        }
      }
      return;
    }
    const replyQuote = event.target.closest('[data-chat-jump-message-id]');
    if (replyQuote) {
      const target = chatMessages.querySelector(`[data-chat-message-id="${Number(replyQuote.dataset.chatJumpMessageId || 0)}"]`);
      target?.scrollIntoView({ behavior: 'smooth', block: 'center' });
      target?.classList.add('highlighted');
      if (target) setTimeout(() => target.classList.remove('highlighted'), 900);
      return;
    }
    const button = event.target.closest('[data-chat-image-url]');
    if (button?.dataset.chatImageUrl) window.hookUpdateCenter.openExternal(button.dataset.chatImageUrl).catch(() => {});
  });
  const pinnedMessage = $('#chatHookPinned');
  let pinnedHoldTimer = 0;
  let pinnedHoldStart = null;
  const cancelPinnedHold = () => { if (pinnedHoldTimer) clearTimeout(pinnedHoldTimer); pinnedHoldTimer = 0; pinnedHoldStart = null; };
  pinnedMessage?.addEventListener('pointerdown', (event) => {
    if (event.pointerType === 'mouse' && event.button !== 0) return;
    if (event.target.closest('button') || chatHookState?.user?.isAdmin !== true || !Number(chatHookState?.chat?.pinnedMessageId || 0)) return;
    cancelPinnedHold();
    pinnedHoldStart = { x: event.clientX, y: event.clientY };
    pinnedHoldTimer = window.setTimeout(() => { pinnedHoldTimer = 0; pinnedHoldStart = null; openPinnedChatHookActions(); }, 520);
  });
  pinnedMessage?.addEventListener('pointermove', (event) => {
    if (pinnedHoldStart && Math.hypot(event.clientX - pinnedHoldStart.x, event.clientY - pinnedHoldStart.y) > 12) cancelPinnedHold();
  });
  ['pointerup', 'pointercancel', 'pointerleave'].forEach((type) => pinnedMessage?.addEventListener(type, cancelPinnedHold));
  pinnedMessage?.addEventListener('contextmenu', (event) => {
    if (event.target.closest('button') || !Number(chatHookState?.chat?.pinnedMessageId || 0)) return;
    event.preventDefault();
    cancelPinnedHold();
    openPinnedChatHookActions();
  });
  $('#chatHookUnpinButton')?.addEventListener('click', (event) => setChatHookPinnedMessage(0, event.currentTarget));
  $('#chatHookAvatarButton')?.addEventListener('click', (event) => {
    event.stopPropagation();
    $('#chatHookAvatarMenu')?.classList.toggle('hidden');
  });
  $('#chatHookAvatarMenu')?.addEventListener('click', async (event) => {
    const action = event.target.closest('[data-chat-avatar-action]')?.dataset.chatAvatarAction;
    if (!action) return;
    $('#chatHookAvatarMenu')?.classList.add('hidden');
    if (action === 'change') {
      $('#chatHookAvatarInput')?.click();
      return;
    }
    if (action === 'remove') {
      const status = $('#chatHookStatus');
      try {
        if (status) status.textContent = 'Removendo foto...';
        const result = await window.hookUpdateCenter.uploadChatAvatar({ remove: true });
        applyChatHookState(result, { full: true });
        renderChatHookMessages(true);
        if (status) status.textContent = 'Foto removida.';
      } catch (error) {
        if (status) status.textContent = friendlyError(error, 'Não foi possível remover a foto.');
      }
    }
  });
  $('#chatHookCurrentAvatar')?.addEventListener('click', (event) => {
    const url = String(event.currentTarget?.dataset.chatImageUrl || '');
    if (url) window.hookUpdateCenter.openExternal(url).catch(() => {});
  });
  $('#chatHookAvatarInput')?.addEventListener('change', async (event) => {
    const status = $('#chatHookStatus');
    try {
      const image = await prepareChatHookAvatar(event.target.files?.[0]);
      if (status) status.textContent = 'Salvando foto...';
      const result = await window.hookUpdateCenter.uploadChatAvatar({ image: { mimeType: image.mimeType, base64: image.base64 } });
      applyChatHookState(result, { full: true });
      renderChatHookMessages(true);
      if (status) status.textContent = 'Foto atualizada.';
    } catch (error) {
      if (status) status.textContent = friendlyError(error, 'Não foi possível alterar a foto.');
    } finally {
      event.target.value = '';
    }
  });
  document.addEventListener('visibilitychange', () => {
    if (isChatHookHomeVisible()) refreshChatHook(!chatHookState).catch(() => {});
  });
  startChatHookPolling();
}




function normalizeLyricsScreenPosition(value, fallback = 'top') {
  const v = String(value || '').trim().toLowerCase();
  if (v === 'bottom' || v === 'below' || v === 'baixo' || v === 'down') return 'bottom';
  if (v === 'top' || v === 'above' || v === 'cima' || v === 'up') return 'top';
  return fallback;
}

function setCheckedIfExists(id, value) {
  const el = document.getElementById(id);
  if (el) el.checked = value === true;
}

function applyLyricsSettingsToForm(settings = {}) {
  const hasOwn = (obj, key) => Object.prototype.hasOwnProperty.call(obj || {}, key);
  const isSlotMap = hasOwn(settings, 1) || hasOwn(settings, '1') || hasOwn(settings, 2) || hasOwn(settings, '2');
  const all = isSlotMap ? settings : { 1: settings, 2: settings };
  const slots = isSlotMap ? [1, 2].filter((slot) => hasOwn(all, slot) || hasOwn(all, String(slot))) : [1, 2];
  slots.forEach((slot) => {
    const data = all[slot] || all[String(slot)] || {};
    if (!data || typeof data !== 'object') return;
    selectedLyricsPresets[slot] = data.preset === 'day' ? 'day' : 'night';
    $$(`[data-lyrics-preset-slot="${slot}"]`).forEach((button) => {
      button.classList.toggle('preset-selected', button.dataset.lyricsPreset === selectedLyricsPresets[slot]);
    });
    const textColor = $(`#lyricsTextColor${slot}`);
    const highlightColor = $(`#lyricsHighlightColor${slot}`);
    const clockColor = $(`#lyricsClockColor${slot}`);
    const textBoxColor = $(`#lyricsTextBoxColor${slot}`);
    const borderColor = $(`#lyricsBorderColor${slot}`);
    const rgbBorderEnabled = $(`#lyricsRgbBorderEnabled${slot}`);
    const rgbWindowBorderEnabled = $(`#lyricsRgbWindowBorderEnabled${slot}`);
    const rgbClockBorderEnabled = $(`#lyricsRgbClockBorderEnabled${slot}`);
    const rgbTextBoxBorderEnabled = $(`#lyricsRgbTextBoxBorderEnabled${slot}`);
    const textCase = $(`#lyricsTextCase${slot}`);
    const fontFamily = $(`#lyricsFontFamily${slot}`);
    const textScale = $(`#lyricsTextScale${slot}`);
    const borderEnabled = $(`#lyricsBorderEnabled${slot}`);
    const windowBorderEnabled = $(`#lyricsWindowBorderEnabled${slot}`);
    const clockBorderEnabled = $(`#lyricsClockBorderEnabled${slot}`);
    const textBoxEnabled = $(`#lyricsTextBoxEnabled${slot}`);
    const clockEnabled = $(`#lyricsClockEnabled${slot}`);
    const songNameEnabled = $(`#lyricsSongNameEnabled${slot}`);
    const songNameColor = $(`#lyricsSongNameColor${slot}`);
    const queueNameColor = $(`#lyricsQueueNameColor${slot}`);
    const queueNameEnabled = $(`#lyricsQueueNameEnabled${slot}`);
    const queueNameDepth = $(`#lyricsQueueNameDepth${slot}`);
    const queueNameFontFamily = $(`#lyricsQueueNameFontFamily${slot}`);
    const songNameFontFamily = $(`#lyricsSongNameFontFamily${slot}`);
    const songNameScale = $(`#lyricsSongNameScale${slot}`);
    const songNamePosition = $(`#lyricsSongNamePosition${slot}`);
    const progressEnabled = $(`#lyricsProgressEnabled${slot}`);
    const progressPosition = $(`#lyricsProgressPosition${slot}`);
    const progressColor = $(`#lyricsProgressColor${slot}`);
    const queueNamePosition = $(`#lyricsQueueNamePosition${slot}`);
    const clockPosition = $(`#lyricsClockPosition${slot}`);
    const clockScale = $(`#lyricsClockScale${slot}`);
    const mediaScale = $(`#lyricsMediaScale${slot}`);
    const previewScale = $(`#lyricsPreviewScale${slot}`);
    const previewEnabled = $(`#lyricsPreviewEnabled${slot}`);
    const alwaysOnTop = $(`#lyricsAlwaysOnTop${slot}`);
    const clearModeButton = $(`#lyricsClearModeButton${slot}`);
    if (textColor) textColor.value = data.textColor || '#ffea00';
    if (highlightColor) highlightColor.value = data.highlightColor || '#00ff55';
    if (clockColor) clockColor.value = data.clockColor || '#00ff55';
    if (textBoxColor) textBoxColor.value = data.textBoxColor || data.textColor || '#ffea00';
    if (borderColor) borderColor.value = data.borderColor || data.clockColor || '#00ff55';
    const legacyRgb = data.rgbBorderEnabled === true;
    if (rgbBorderEnabled) rgbBorderEnabled.checked = legacyRgb;
    if (rgbWindowBorderEnabled) rgbWindowBorderEnabled.checked = (data.rgbWindowBorderEnabled ?? legacyRgb) === true;
    if (rgbClockBorderEnabled) rgbClockBorderEnabled.checked = data.rgbClockBorderEnabled === true;
    if (rgbTextBoxBorderEnabled) rgbTextBoxBorderEnabled.checked = data.rgbTextBoxBorderEnabled === true;
    if (textCase) {
      textCase.value = data.textCase === 'lowercase'
        ? 'lowercase'
        : (data.textCase === 'original' ? 'original' : 'uppercase');
    }
    if (fontFamily) fontFamily.value = data.fontFamily || 'Arial';
    if (textScale) textScale.value = String(Math.round((Number(data.textScale || 1) || 1) * 100));
    if (borderEnabled) borderEnabled.checked = data.borderEnabled !== false;
    if (windowBorderEnabled) windowBorderEnabled.checked = data.windowBorderEnabled ?? data.borderEnabled ?? true;
    if (clockBorderEnabled) clockBorderEnabled.checked = data.clockBorderEnabled ?? data.borderEnabled ?? true;
    if (textBoxEnabled) textBoxEnabled.checked = data.textBoxEnabled ?? true;
    if (clockEnabled) clockEnabled.checked = data.clockEnabled !== false;
    if (songNameEnabled) songNameEnabled.checked = data.songNameEnabled === true;
    if (songNameColor) songNameColor.value = data.songNameColor || data.clockColor || '#00ff55';
    if (queueNameColor) queueNameColor.value = data.queueNameColor || '#ffea00';
    if (queueNameEnabled) queueNameEnabled.checked = data.queueNameEnabled !== false;
    if (queueNameDepth) queueNameDepth.value = String(Math.max(0, Math.min(240, Math.round(Number(data.queueNameDepth ?? 80) || 80))));
    if (queueNameFontFamily) queueNameFontFamily.value = data.queueNameFontFamily || data.songNameFontFamily || data.fontFamily || 'Arial';
    if (songNameFontFamily) songNameFontFamily.value = data.songNameFontFamily || data.fontFamily || 'Arial';
    if (songNameScale) songNameScale.value = String(Math.round((Number(data.songNameScale || 1) || 1) * 100));
    if (songNamePosition) songNamePosition.value = normalizeLyricsScreenPosition(data.songNamePosition, 'top');
    if (progressEnabled) progressEnabled.checked = data.progressEnabled === true;
    if (progressPosition) progressPosition.value = normalizeLyricsScreenPosition(data.progressPosition, 'bottom');
    if (progressColor) progressColor.value = data.progressColor || '#ffea00';
    if (queueNamePosition) queueNamePosition.value = normalizeLyricsScreenPosition(data.queueNamePosition, 'top');
    if (clockPosition) clockPosition.value = data.clockPosition === 'bottom' ? 'bottom' : 'top';
    if (clockScale) clockScale.value = String(Math.round((Number(data.clockScale || 1) || 1) * 100));
    if (mediaScale) mediaScale.value = String(Math.round((Number(data.mediaScale || 1) || 1) * 100));
    if (previewScale) previewScale.value = String(Math.round((Number(data.previewScale || 1) || 1) * 100));
    const alongside = $(`#lyricsWithPreview${slot}`);
    const displayMode = $(`#lyricsDisplayMode${slot}`);
    if (alongside) alongside.checked = data.lyricsWithPreview === true;
    if (displayMode) displayMode.value = data.lyricsDisplayMode || 'page';
    if (previewEnabled) previewEnabled.checked = data.previewEnabled !== false;
    const ignorePreview = $(`#lyricsIgnorePreview${slot}`);
    if (ignorePreview) ignorePreview.checked = data.ignorePreview === true;
    if (alwaysOnTop) alwaysOnTop.checked = data.alwaysOnTop === true;
    setCheckedIfExists(`lyricsAlwaysOnTopQuick${slot}`, data.alwaysOnTop === true);
    if (clearModeButton) {
      const active = data.clearMode === true;
      clearModeButton.classList.toggle('active', active);
      clearModeButton.setAttribute('aria-pressed', active ? 'true' : 'false');
      clearModeButton.textContent = active ? 'Modo Clear ON' : 'Modo Clear';
    }
  });
}

function applyTechnicalNoticeSettingsToForm(settings = {}) {
  const textColor = $('#technicalNoticeTextColor');
  const flashColor = $('#technicalNoticeFlashColor');
  const fontFamily = $('#technicalNoticeFontFamily');
  const window1Enabled = $('#technicalNoticeWindow1Enabled');
  const window2Enabled = $('#technicalNoticeWindow2Enabled');
  const emojiEnabled = $('#technicalNoticeEmojiEnabled');
  const emojiInput = $('#technicalNoticeEmoji');
  const emojiPreview = $('#technicalNoticeEmojiPreview');
  const emojiButton = $('#technicalNoticeEmojiPickerButton');
  const recadosPassword = $('#technicalNoticeRecadosPassword');
  const emoji = String(settings.emoji || '⚠️').trim().replace(/[\r\n\t]+/g, '').slice(0, 8) || '⚠️';
  if (textColor) textColor.value = settings.textColor || '#ffea00';
  if (flashColor) flashColor.value = settings.flashColor || '#ff0000';
  if (fontFamily) fontFamily.value = settings.fontFamily || 'Arial';
  if (window1Enabled) window1Enabled.checked = settings.window1Enabled !== false;
  if (window2Enabled) window2Enabled.checked = settings.window2Enabled !== false;
  if (emojiEnabled) emojiEnabled.checked = settings.emojiEnabled !== false;
  if (emojiInput) emojiInput.value = emoji;
  if (emojiPreview) emojiPreview.textContent = emoji;
  if (emojiButton) emojiButton.setAttribute('aria-label', `Emoji do recado: ${emoji}`);
  if (recadosPassword) recadosPassword.value = String(settings.recadosPassword || '');
  recadosHubTemplates = [0, 1, 2].map((index) => String(settings.recadosTemplates?.[index] || ''));
  if (recadosHubSelectedSlot !== 'global' && !recadosHubEditingTemplate) syncHubRecadosModal();
}

async function refreshLyricsSettings() {
  try {
    applyLyricsSettingsToForm(await window.hookUpdateCenter.getLyricsSettings());
  } catch (_) {}
  try {
    applyTechnicalNoticeSettingsToForm(await window.hookUpdateCenter.getTechnicalNoticeSettings());
  } catch (_) {}
}

async function saveLyricsSettingsFromForm(slot = 1) {
  const id = Number(slot) === 2 ? 2 : 1;
  const payload = {
    slot: id,
    preset: selectedLyricsPresets[id] === 'day' ? 'day' : 'night',
    textColor: $(`#lyricsTextColor${id}`)?.value || '#ffea00',
    highlightColor: $(`#lyricsHighlightColor${id}`)?.value || '#00ff55',
    clockColor: $(`#lyricsClockColor${id}`)?.value || '#00ff55',
    textBoxColor: $(`#lyricsTextBoxColor${id}`)?.value || $(`#lyricsTextColor${id}`)?.value || '#ffea00',
    borderColor: $(`#lyricsBorderColor${id}`)?.value || $(`#lyricsClockColor${id}`)?.value || '#00ff55',
    rgbBorderEnabled: $(`#lyricsRgbWindowBorderEnabled${id}`)?.checked === true,
    rgbWindowBorderEnabled: $(`#lyricsRgbWindowBorderEnabled${id}`)?.checked === true,
    rgbClockBorderEnabled: $(`#lyricsRgbClockBorderEnabled${id}`)?.checked === true,
    rgbTextBoxBorderEnabled: $(`#lyricsRgbTextBoxBorderEnabled${id}`)?.checked === true,
    textCase: ['lowercase', 'original'].includes($(`#lyricsTextCase${id}`)?.value)
      ? $(`#lyricsTextCase${id}`).value
      : 'uppercase',
    fontFamily: $(`#lyricsFontFamily${id}`)?.value || 'Arial',
    textScale: Math.max(0.5, Math.min(1.25, (Number($(`#lyricsTextScale${id}`)?.value || 100) / 100))),
    borderEnabled: $(`#lyricsWindowBorderEnabled${id}`)?.checked !== false,
    windowBorderEnabled: $(`#lyricsWindowBorderEnabled${id}`)?.checked !== false,
    clockBorderEnabled: $(`#lyricsClockBorderEnabled${id}`)?.checked !== false,
    textBoxEnabled: $(`#lyricsTextBoxEnabled${id}`)?.checked !== false,
    clockEnabled: $(`#lyricsClockEnabled${id}`)?.checked !== false,
    songNameEnabled: $(`#lyricsSongNameEnabled${id}`)?.checked === true,
    songNameColor: $(`#lyricsSongNameColor${id}`)?.value || $(`#lyricsClockColor${id}`)?.value || '#00ff55',
    queueNameColor: $(`#lyricsQueueNameColor${id}`)?.value || '#ffea00',
    queueNameEnabled: $(`#lyricsQueueNameEnabled${id}`)?.checked !== false,
    queueNamePosition: normalizeLyricsScreenPosition($(`#lyricsQueueNamePosition${id}`)?.value, 'top'),
    queueNameDepth: Math.max(0, Math.min(240, Math.round(Number($(`#lyricsQueueNameDepth${id}`)?.value || 80)))),
    queueNameFontFamily: $(`#lyricsQueueNameFontFamily${id}`)?.value || $(`#lyricsSongNameFontFamily${id}`)?.value || $(`#lyricsFontFamily${id}`)?.value || 'Arial',
    songNameFontFamily: $(`#lyricsSongNameFontFamily${id}`)?.value || $(`#lyricsFontFamily${id}`)?.value || 'Arial',
    songNameScale: Math.max(0.5, Math.min(3, (Number($(`#lyricsSongNameScale${id}`)?.value || 100) / 100))),
    songNamePosition: normalizeLyricsScreenPosition($(`#lyricsSongNamePosition${id}`)?.value, 'top'),
    progressEnabled: $(`#lyricsProgressEnabled${id}`)?.checked === true,
    progressPosition: normalizeLyricsScreenPosition($(`#lyricsProgressPosition${id}`)?.value, 'bottom'),
    progressColor: $(`#lyricsProgressColor${id}`)?.value || '#ffea00',
    clockPosition: $(`#lyricsClockPosition${id}`)?.value === 'bottom' ? 'bottom' : 'top',
    clockScale: Math.max(0.5, Math.min(2.5, (Number($(`#lyricsClockScale${id}`)?.value || 100) / 100))),
    mediaScale: Math.max(0.5, Math.min(1, (Number($(`#lyricsMediaScale${id}`)?.value || 100) / 100))),
    lyricsWithPreview: $(`#lyricsWithPreview${id}`)?.checked === true,
    lyricsDisplayMode: $(`#lyricsDisplayMode${id}`)?.value || 'page',
    previewEnabled: $(`#lyricsPreviewEnabled${id}`)?.checked !== false,
    ignorePreview: $(`#lyricsIgnorePreview${id}`)?.checked === true,
    previewScale: Math.max(0.5, Math.min(1, (Number($(`#lyricsPreviewScale${id}`)?.value || 100) / 100))),
    alwaysOnTop: ($(`#lyricsAlwaysOnTop${id}`)?.checked === true) || ($(`#lyricsAlwaysOnTopQuick${id}`)?.checked === true),
    clearMode: $(`#lyricsClearModeButton${id}`)?.getAttribute('aria-pressed') === 'true'
  };
  const saved = await window.hookUpdateCenter.saveLyricsSettings(payload);
  // Atualiza apenas o slot salvo; nunca reaplica defaults na outra janela.
  applyLyricsSettingsToForm({ [id]: saved });
  return saved;
}

async function saveTechnicalNoticeSettingsFromForm() {
  const payload = {
    textColor: $('#technicalNoticeTextColor')?.value || '#ffea00',
    flashColor: $('#technicalNoticeFlashColor')?.value || '#ff0000',
    fontFamily: $('#technicalNoticeFontFamily')?.value || 'Arial',
    window1Enabled: $('#technicalNoticeWindow1Enabled')?.checked !== false,
    window2Enabled: $('#technicalNoticeWindow2Enabled')?.checked !== false,
    emojiEnabled: $('#technicalNoticeEmojiEnabled')?.checked !== false,
    emoji: ($('#technicalNoticeEmoji')?.value || '⚠️').trim().slice(0, 8) || '⚠️',
    recadosPassword: ($('#technicalNoticeRecadosPassword')?.value || '').trim(),
    recadosTemplates: recadosHubTemplates.map((text) => String(text || '').trim())
  };
  const saved = await window.hookUpdateCenter.saveTechnicalNoticeSettings(payload);
  applyTechnicalNoticeSettingsToForm(saved);
  return saved;
}

async function saveAllTelepromptSettingsFromForm() {
  await saveLyricsSettingsFromForm(1);
  await saveLyricsSettingsFromForm(2);
  await saveTechnicalNoticeSettingsFromForm();
}

async function exportTelepromptBackupFromForm() {
  await saveAllTelepromptSettingsFromForm();
  return window.hookUpdateCenter.exportLyricsBackup();
}

async function importTelepromptBackupToForm() {
  const result = await window.hookUpdateCenter.importLyricsBackup();
  if (result?.ok) {
    if (result.lyrics) applyLyricsSettingsToForm(result.lyrics);
    if (result.technicalNoticeSettings) applyTechnicalNoticeSettingsToForm(result.technicalNoticeSettings);
  }
  return result;
}



const lyricsAutoApplyTimers = { 1: null, 2: null, technical: null };
async function autoSaveLyricsSettings(slot) {
  const id = Number(slot) === 2 ? 2 : 1;
  clearTimeout(lyricsAutoApplyTimers[id]);
  lyricsAutoApplyTimers[id] = setTimeout(async () => {
    try {
      await saveLyricsSettingsFromForm(id);
    } catch (error) {
      console.warn('Auto-save Teleprompt settings failed', error);
    }
  }, 80);
}

async function autoSaveTechnicalNoticeSettings() {
  clearTimeout(lyricsAutoApplyTimers.technical);
  lyricsAutoApplyTimers.technical = setTimeout(async () => {
    try {
      await saveTechnicalNoticeSettingsFromForm();
    } catch (error) {
      console.warn('Auto-save technical notice settings failed', error);
    }
  }, 100);
}


function setupTechnicalNoticeEmojiPicker() {
  const button = $('#technicalNoticeEmojiPickerButton');
  const popover = $('#technicalNoticeEmojiPicker');
  const input = $('#technicalNoticeEmoji');
  const preview = $('#technicalNoticeEmojiPreview');
  if (!button || !popover || !input || popover.dataset.ready === '1') return;

  const emojis = [
    '⚠️', '✅', '❌', '🔔', '📢', '🎵', '🎶', '🔥',
    '⭐', '✨', '💡', '🙏', '🙌', '👀', '⏰', '🚨',
    '🎤', '🎧', '🎹', '🥁', '🎸', '🎺', '📌', '➡️',
    '⬅️', '⬆️', '⬇️', '🟢', '🟡', '🔴', '🔵', '🟣'
  ];

  popover.innerHTML = emojis.map((emoji) => (
    `<button class="emoji-option" type="button" data-emoji="${emoji}" role="option">${emoji}</button>`
  )).join('');

  const closePicker = () => {
    popover.classList.add('hidden');
    button.setAttribute('aria-expanded', 'false');
  };

  const openPicker = () => {
    popover.classList.remove('hidden');
    button.setAttribute('aria-expanded', 'true');
  };

  button.addEventListener('click', (event) => {
    event.preventDefault();
    event.stopPropagation();
    if (popover.classList.contains('hidden')) openPicker();
    else closePicker();
  });

  popover.querySelectorAll('.emoji-option').forEach((option) => {
    option.addEventListener('click', (event) => {
      event.preventDefault();
      event.stopPropagation();
      const emoji = option.dataset.emoji || '⚠️';
      input.value = emoji;
      if (preview) preview.textContent = emoji;
      closePicker();
      autoSaveTechnicalNoticeSettings();
    });
  });

  document.addEventListener('click', (event) => {
    if (popover.classList.contains('hidden')) return;
    if (popover.contains(event.target) || button.contains(event.target)) return;
    closePicker();
  });

  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape') closePicker();
  });

  popover.dataset.ready = '1';
}

function setupLyricsAutoApply() {
  setupTechnicalNoticeEmojiPicker();
  [1, 2].forEach((slot) => {
    const ids = [
      `lyricsTextColor${slot}`,
      `lyricsHighlightColor${slot}`,
      `lyricsClockColor${slot}`,
      `lyricsTextBoxColor${slot}`,
      `lyricsBorderColor${slot}`, 
      `lyricsRgbWindowBorderEnabled${slot}`,
      `lyricsRgbClockBorderEnabled${slot}`,
      `lyricsRgbTextBoxBorderEnabled${slot}`,
      `lyricsTextCase${slot}`,
      `lyricsFontFamily${slot}`,
      `lyricsTextScale${slot}`,
      `lyricsBorderEnabled${slot}`,
      `lyricsWindowBorderEnabled${slot}`,
      `lyricsClockBorderEnabled${slot}`,
      `lyricsTextBoxEnabled${slot}`,
      `lyricsClockEnabled${slot}`,
      `lyricsSongNameEnabled${slot}`,
      `lyricsQueueNameEnabled${slot}`,
      `lyricsSongNameColor${slot}`,
      `lyricsQueueNameColor${slot}`,
      `lyricsQueueNameDepth${slot}`,
      `lyricsQueueNamePosition${slot}`,
      `lyricsSongNameFontFamily${slot}`,
      `lyricsSongNameScale${slot}`,
      `lyricsSongNamePosition${slot}`,
      `lyricsProgressEnabled${slot}`,
      `lyricsProgressPosition${slot}`,
      `lyricsProgressColor${slot}`,
      `lyricsClockPosition${slot}`,
      `lyricsClockScale${slot}`,
      `lyricsMediaScale${slot}`,
      `lyricsPreviewScale${slot}`,
      `lyricsPreviewEnabled${slot}`,
      `lyricsWithPreview${slot}`,
      `lyricsDisplayMode${slot}`,
      `lyricsIgnorePreview${slot}`,
      `lyricsAlwaysOnTop${slot}`,
      `lyricsClearModeButton${slot}`
    ];
    ids.forEach((id) => {
      const el = $(`#${id}`);
      if (!el || el.dataset.autoApplyLyrics === '1') return;
      el.dataset.autoApplyLyrics = '1';
      if (el.classList && el.classList.contains('clear-mode-button')) {
        el.addEventListener('click', () => {
          const active = el.getAttribute('aria-pressed') === 'true';
          el.setAttribute('aria-pressed', active ? 'false' : 'true');
          el.classList.toggle('active', !active);
          el.textContent = !active ? 'Modo Clear ON' : 'Modo Clear';
          autoSaveLyricsSettings(slot);
        });
        return;
      }
      const eventName = el.type === 'range' || el.type === 'color' ? 'input' : 'change';
      el.addEventListener(eventName, () => autoSaveLyricsSettings(slot));
      if (eventName !== 'change') el.addEventListener('change', () => autoSaveLyricsSettings(slot));
    });
  });

  ['technicalNoticeTextColor', 'technicalNoticeFlashColor', 'technicalNoticeFontFamily', 'technicalNoticeWindow1Enabled', 'technicalNoticeWindow2Enabled', 'technicalNoticeEmojiEnabled', 'technicalNoticeRecadosPassword'].forEach((id) => {
    const el = $(`#${id}`);
    if (!el || el.dataset.autoApplyNotice === '1') return;
    el.dataset.autoApplyNotice = '1';
    const eventName = (el.type === 'color' || el.type === 'text') ? 'input' : 'change';
    el.addEventListener(eventName, autoSaveTechnicalNoticeSettings);
    if (eventName !== 'change') el.addEventListener('change', autoSaveTechnicalNoticeSettings);
  });
}

function renderBridgeState(bridge) {
  if (!bridge) return;
  currentBridgeState = bridge;
  const runningText = $('#bridgeRunningText');
  if (runningText) {
    runningText.textContent = bridge.running
      ? (bridge.waitingForSelectedNetwork
          ? `Aguardando conexão do adaptador ${bridge.selectedNetworkName}. Sua escolha foi mantida.`
          : bridge.networkAvailable === false ? 'Aguardando rede local. A conexão será atualizada automaticamente.' : 'Conexão ativa. O Hook Center já está funcionando.')
      : (bridge.error ? 'Conexão parada. Clique em Reiniciar conexão e tente novamente.' : 'Conexão parada.');
    runningText.classList.toggle('ok-text', !!bridge.running && bridge.networkAvailable !== false);
  }
  const bridgeAddressEl = $('#bridgeLanIp');
  if (bridgeAddressEl) {
    const port = bridge.directorPort || 47831;
    const shortAddress = bridge.networkAvailable !== false && bridge.lanIp ? `${bridge.lanIp}:${port}` : '';
    const fullAddress = bridge.networkAvailable === false ? '' : bridge.directorUrl || (bridge.lanIp ? `http://${bridge.lanIp}:${port}` : '');
    bridgeAddressEl.textContent = shortAddress || '--';
    bridgeAddressEl.title = fullAddress || shortAddress || '';
  }
  renderBridgeNetworkOptions(bridge);
  const qrImage = $('#browserQrImage');
  if (qrImage) {
    if (bridge.qrCodeUrl && bridge.running && bridge.networkAvailable !== false) {
      if (qrImage.dataset.bridgeQrUrl !== bridge.qrCodeUrl) {
        qrImage.dataset.bridgeQrUrl = bridge.qrCodeUrl;
        qrImage.src = `${bridge.qrCodeUrl}&t=${Date.now()}`;
      }
      qrImage.classList.remove('hidden');
    } else {
      qrImage.removeAttribute('src');
      delete qrImage.dataset.bridgeQrUrl;
      qrImage.classList.add('hidden');
    }
  }
  if ($('#bridgeDirectorPort')) $('#bridgeDirectorPort').textContent = String(bridge.directorPort || '--');
  if ($('#bridgeMusiciansPort')) $('#bridgeMusiciansPort').textContent = String(bridge.musiciansPort || '--');
  if ($('#bridgeScriptsDir')) $('#bridgeScriptsDir').textContent = bridge.scriptsDir || '--';
}

function renderBridgeNetworkOptions(bridge = currentBridgeState) {
  const container = $('#bridgeNetworkOptions');
  if (!container || !bridge) return;
  const networks = Array.isArray(bridge.lanIps)
    ? bridge.lanIps : [];
  const selectedIp = String(
    bridge.selectedNetworkIp || bridge.lanIp || '');
  container.innerHTML = '';
  if (bridge.waitingForSelectedNetwork) {
    const pending = document.createElement('button');
    pending.type = 'button';
    pending.disabled = true;
    pending.className = 'bridge-network-option bridge-network-option-selected';
    const name = document.createElement('strong');
    name.textContent = bridge.selectedNetworkName || 'Rede escolhida';
    const status = document.createElement('span');
    status.textContent = 'Selecionado · aguardando conexão';
    pending.append(name, status);
    container.appendChild(pending);
  }
  if (!networks.length) {
    if (bridge.waitingForSelectedNetwork) return;
    const empty = document.createElement('p');
    empty.className = 'muted';
    empty.textContent = 'Nenhuma rede local encontrada.';
    container.appendChild(empty);
    return;
  }
  networks.forEach((item) => {
    const ip = String(item?.ip || '');
    const selected = !bridge.waitingForSelectedNetwork && !!ip && ip === selectedIp;
    const button = document.createElement('button');
    button.type = 'button';
    button.className =
      `bridge-network-option${selected
        ? ' bridge-network-option-selected' : ''}`;
    button.dataset.networkIp = ip;

    const name = document.createElement('strong');
    name.textContent = String(item?.name || 'Rede');
    const address = document.createElement('span');
    address.textContent = ip || '--';
    button.append(name, address);
    if (selected) {
      const badge = document.createElement('em');
      badge.textContent = 'EM USO';
      button.appendChild(badge);
    }
    container.appendChild(button);
  });
}

async function openBridgeNetworkModal() {
  $('#bridgeNetworkModal')?.classList.remove('hidden');
  try {
    const bridge =
      await window.hookUpdateCenter.getBridgeState();
    renderBridgeState(bridge);
  } catch (_) {
    renderBridgeNetworkOptions();
  }
  $('#closeBridgeNetworkModalButton')?.focus();
}

function closeBridgeNetworkModal() {
  $('#bridgeNetworkModal')?.classList.add('hidden');
}

async function selectBridgeNetworkFromModal(ip) {
  const selectedIp = String(ip || '');
  if (!selectedIp) return;
  const buttons = $$('#bridgeNetworkOptions button');
  buttons.forEach((button) => { button.disabled = true; });
  try {
    const bridge =
      await window.hookUpdateCenter.selectBridgeNetwork({
        ip: selectedIp
      });
    renderBridgeState(bridge);
    closeBridgeNetworkModal();
    showModal({
      title: 'Rede do app alterada',
      message:
        'O endereço e o QR Code agora usam a rede escolhida.',
      type: 'success'
    });
  } catch (error) {
    showModal({
      title: 'Erro ao trocar a rede',
      message: friendlyError(error,
        'Não foi possível usar a rede escolhida.'),
      type: 'error'
    });
    await refreshBridgeState();
  } finally {
    buttons.forEach((button) => { button.disabled = false; });
  }
}


function getLicenseDevices() {
  const license = state?.license || {}
  return Array.isArray(license.devices) ? license.devices : []
}

function renderDevices() {
  if (!state) return
  const license = state.license || {}
  const devices = getLicenseDevices()
  const email = license.email || state.deviceLoginEmail || ''
  const deviceName = state.deviceName || ''
  const devicesNameInput = $('#devicesNameInput')
  const deviceNameInlineInput = $('#deviceNameInlineInput')
  if ($('#devicesAccountEmail')) $('#devicesAccountEmail').textContent = email || 'Conta autenticada'
  if (devicesNameInput) devicesNameInput.value = deviceName
  if (deviceNameInlineInput) deviceNameInlineInput.value = deviceName
  if ($('#devicesUsedText')) $('#devicesUsedText').textContent = String(license.devicesUsed ?? devices.length ?? '--')
  if ($('#devicesLimitText')) $('#devicesLimitText').textContent = String(license.maxDevices ?? '--')
  const current = devices.find((d) => d.current)
  if ($('#currentDeviceStatusText')) $('#currentDeviceStatusText').textContent = current ? 'Ativado' : 'Não ativado'
  const list = $('#devicesList')
  if (!list) return
  if (!devices.length) {
    list.innerHTML = '<p class="muted">Nenhum dispositivo carregado.</p>'
    return
  }
  list.innerHTML = devices.map((device) => {
    const name = escapeHtml(device.name || device.computerName || 'Dispositivo')
    const platform = escapeHtml(device.platform || '')
    const lastSeen = device.lastSeenAt ? formatDate(device.lastSeenAt) : '--'
    const machineId = escapeHtml(device.machineId || device.id || '')
    return `<div class="device-row ${device.current ? 'current-device' : ''}"><div><strong>${name}</strong><span>${platform || 'Sistema'} • ${lastSeen}${device.current ? ' • este computador' : ''}</span></div><button class="secondary-button device-remove-button" data-remove-device="${machineId}">Remover</button></div>`
  }).join('')
  list.querySelectorAll('[data-remove-device]').forEach((button) => {
    button.addEventListener('click', async () => {
      const machineId = button.getAttribute('data-remove-device')
      const isCurrentDevice = button.closest('.device-row')?.classList.contains('current-device')
      const ok = await confirmModal({
        title: isCurrentDevice ? 'Remover este computador' : 'Remover dispositivo',
        message: isCurrentDevice
          ? 'Este computador será removido da licença agora. Para usar o VS Hook novamente nele, será necessário ativar de novo.'
          : 'Remover este computador da licença?',
        type:'info',
        okText:'Remover',
        cancelText:'Cancelar'
      })
      if (!ok) return
      try {
        button.disabled = true
        button.textContent = 'Removendo...'
        const result = await runEmailVerifiedLicenseAction(
          (verification) => window.hookUpdateCenter.removeLicenseDevice({ machineId, ...verification }),
          'Confirmar remoção'
        )
        if (!result) return
        renderState(result.state || await window.hookUpdateCenter.getState())
        $('#devicesMessage').textContent = isCurrentDevice ? 'Este computador foi removido da licença.' : 'Dispositivo removido.'
        if (isCurrentDevice) {
          showModal({ title:'Computador removido', message:'Este computador foi removido da licença. Para usar o VS Hook novamente nele, faça uma nova ativação.', type:'info' })
        }
      } catch (error) {
        showModal({ title:'Dispositivos', message:friendlyError(error, 'Não foi possível remover o dispositivo. Tente novamente.'), type:'error' })
      } finally {
        if (button.isConnected) {
          button.disabled = false
          button.textContent = 'Remover'
        }
      }
    })
  })
}

function promptDeviceNameModal(initialValue = '') {
  return new Promise((resolve) => {
    const backdrop = $('#deviceNameModal')
    const input = $('#deviceNameModalInput')
    const error = $('#deviceNameModalError')
    if (!backdrop || !input) return resolve('')
    input.value = initialValue || state?.deviceName || ''
    error.textContent = ''
    backdrop.classList.remove('hidden')
    setTimeout(() => input.focus(), 30)
    const cleanup = (value) => {
      backdrop.classList.add('hidden')
      $('#deviceNameModalSave')?.removeEventListener('click', onSave)
      $('#deviceNameModalCancel')?.removeEventListener('click', onCancel)
      input.removeEventListener('keydown', onKey)
      resolve(value)
    }
    const onSave = async () => {
      const value = input.value.trim()
      if (!value) { error.textContent = 'Digite um nome para este dispositivo.'; return }
      try {
        const result = await window.hookUpdateCenter.setDeviceName({ deviceName: value })
        renderState(result.state || await window.hookUpdateCenter.getState())
        cleanup(value)
      } catch (error) {
        error.textContent = friendlyError(error, 'Ocorreu um erro. Contate o suporte.')
      }
    }
    const onCancel = () => cleanup('')
    const onKey = (event) => { if (event.key === 'Enter') onSave(); if (event.key === 'Escape') onCancel() }
    $('#deviceNameModalSave')?.addEventListener('click', onSave)
    $('#deviceNameModalCancel')?.addEventListener('click', onCancel)
    input.addEventListener('keydown', onKey)
  })
}

async function ensureDeviceName() {
  const current = String(state?.deviceName || '').trim()
  if (current) return current
  return await promptDeviceNameModal(current)
}

function updateLyricsWindowButtons() {
  const windows = state?.lyricsWindows || {};
  const oneOpen = !!windows.oneOpen;
  const twoOpen = !!windows.twoOpen;
  const oneButton = $('#openLyricsOneButton');
  const twoButton = $('#openLyricsTwoButton');
  if (oneButton) {
    oneButton.textContent = oneOpen ? 'Fechar Teleprompt 1' : 'Abrir Teleprompt 1';
    oneButton.classList.toggle('danger-button', oneOpen);
  }
  if (twoButton) {
    twoButton.textContent = twoOpen ? 'Fechar Teleprompt 2' : 'Abrir Teleprompt 2';
    twoButton.classList.toggle('danger-button', twoOpen);
  }
}

function isTestClientUpdate(update) {
  if (!update) return false;
  const source = String(update.source || update.origin || '').toLowerCase();
  return Boolean(
    update.testClient ||
    update.isTestClient ||
    update.clientTest ||
    update.test_client ||
    source === 'test-client' ||
    source === 'cliente-teste'
  );
}


function formatHookCenterDisplayVersion(version) {
  const raw = String(version || '2.1.0').replace(/^v/i, '').trim();
  const numeric = raw
    .replace(/[^0-9.].*$/g, '')
    .replace(/\.0$/g, '');
  const base = numeric || raw || '2.1';
  return `v${base} C`;
}

function updateDescriptionFits(element) {
  return element.scrollHeight <= element.clientHeight + 1
    && element.scrollWidth <= element.clientWidth + 1;
}

function fitUpdateDescriptionText() {
  if (updateDescriptionFitFrame) cancelAnimationFrame(updateDescriptionFitFrame);
  updateDescriptionFitFrame = requestAnimationFrame(() => {
    updateDescriptionFitFrame = 0;
    const card = $('#updateDescriptionCard');
    const description = $('#updateDescription');
    if (!card || !description || card.classList.contains('hidden') || !description.textContent) {
      description?.style.removeProperty('font-size');
      return;
    }

    const maximumFontSize = 17;
    const minimumFontSize = 11;
    description.style.setProperty('font-size', `${maximumFontSize}px`, 'important');
    if (updateDescriptionFits(description)) return;

    let lower = minimumFontSize;
    let upper = maximumFontSize;
    for (let index = 0; index < 12; index += 1) {
      const candidate = (lower + upper) / 2;
      description.style.setProperty('font-size', `${candidate}px`, 'important');
      if (updateDescriptionFits(description)) lower = candidate;
      else upper = candidate;
    }

    const fittedSize = Math.max(minimumFontSize, Math.floor(lower * 10) / 10);
    description.style.setProperty('font-size', `${fittedSize}px`, 'important');
  });
}

function showBackendUpdateDescription(value) {
  const card = $('#updateDescriptionCard');
  const description = $('#updateDescription');
  if (!card || !description) return;
  description.textContent = String(value || '').trim();
  card.classList.remove('hidden');
  card.setAttribute('aria-hidden', 'false');
  fitUpdateDescriptionText();
}

function renderState(nextState) {
  state = nextState;
  syncAccountAccessState(state);
  updateLyricsWindowButtons();
  $('#currentVersion').textContent = formatHookCenterDisplayVersion(state.statusDisplayVersion || state.currentVersion);
  const installedVersionLabel = state.installedVsHookVersion ? `v${String(state.installedVsHookVersion).replace(/^v/i, '')}` : '--';
  const installedVersionEl = $('#installedVsHookVersion');
  if (installedVersionEl) installedVersionEl.textContent = installedVersionLabel;
  const homeInstalledVersionAlwaysEl = $('#homeInstalledVsHookVersionAlways');
  if (homeInstalledVersionAlwaysEl) homeInstalledVersionAlwaysEl.textContent = installedVersionLabel;
  const statusInstalledVersionEl = $('#statusInstalledVsHookVersion');
  if (statusInstalledVersionEl) statusInstalledVersionEl.textContent = installedVersionLabel;
  const statusUpdateInstalledVersionEl = $('#statusUpdateInstalledVersion');
  if (statusUpdateInstalledVersionEl) statusUpdateInstalledVersionEl.textContent = installedVersionLabel;
  const machineIdCodeEl = $('#machineIdCode');
  if (machineIdCodeEl) machineIdCodeEl.textContent = state.machineId || state.license?.machineId || '--';
  $('#lastCheck').textContent = formatDate(state.lastCheck);
  const statusTestUpdate = isTestClientUpdate(state.testClientUpdate) ? state.testClientUpdate : null;
  $('#updateStatus').textContent = statusTestUpdate ? 'Atualização de cliente teste disponível' : 'Sem atualização de cliente teste';

  const hc = state.hookCenterLatest || {};
  const hcLearnButton = $('#hookCenterLearnButton');
  const hasTutorial = !!(hc.tutorialUrl || hc.learnUrl || hc.videoUrl);
  if (hcLearnButton) {
    hcLearnButton.classList.toggle('hidden', !hasTutorial);
    hcLearnButton.disabled = !hasTutorial;
    hcLearnButton.textContent = 'Quero aprender tudo sobre o VS Hook';
    hcLearnButton.removeAttribute('title');
  }
  const hasLatest = !!state.latestUpdate;
  const hasHookCenterUpdate = state.hookCenterUpdateAvailable === true;
  const hasHomeUpdate = hasLatest || hasHookCenterUpdate;
  const hasStatusTestUpdate = !!statusTestUpdate;
  $('#noUpdateCard').classList.toggle('hidden', hasHomeUpdate);
  $('#updateCard').classList.toggle('hidden', !hasHomeUpdate);
  $('#installedVsHookVersionLine')?.classList.toggle('hidden', !hasLatest);
  $('#statusNoUpdateInstallCard')?.classList.toggle('hidden', hasStatusTestUpdate);
  $('#statusUpdateInstallCard')?.classList.toggle('hidden', !hasStatusTestUpdate);

  if (hasLatest) {
    const update = state.latestUpdate;
    // A descrição da atualização do VS Hook fica exclusivamente no card separado de cima.
    // Remove do DOM qualquer descrição herdada que ainda exista dentro dos cards do VS Hook.
    document.querySelectorAll('#updateCard .description, #updateCard [data-update-description], #updateCard .changelog, #noUpdateCard .description, #statusUpdateInstallCard .description, #statusUpdateDescription').forEach((el) => el.remove());
    const vsHookTitle = update.title || `VS Hook ${update.version || ''}`;
    const displayTitle = hasHookCenterUpdate ? `${vsHookTitle} + Hook Center` : vsHookTitle;
    const displayVersion = hasHookCenterUpdate ? '2 ATUALIZAÇÕES' : (update.version ? `v${update.version}` : 'VS Hook');
    $('#updateTitle').textContent = displayTitle;
    $('#versionBadge').textContent = displayVersion;
    const homeDescriptionCard = $('#updateDescriptionCard');
    const homeDescription = $('#updateDescription');
    if (homeDescriptionCard && homeDescription) {
      // Exibe somente a descrição publicada para o pacote VS Hook no backend.
      // Não acrescenta título, versão, changelog ou dados da atualização da Hook Center.
      showBackendUpdateDescription(update.description);
    }

    const rawYoutubeUrl = update.youtubeUrl || '';
    currentYoutubeWatchUrl = normalizeYoutubeWatchUrl(rawYoutubeUrl);
    $('#openVideoModalButton')?.classList.toggle('hidden', !currentYoutubeWatchUrl);

    // A descrição/changelog da atualização do VS Hook fica exclusivamente no card amarelo separado.
    // Não renderiza lista dentro do card principal para evitar duplicidade e liberar espaço.
    const changelogListEl = $('#changelogList');
    if (changelogListEl) {
      changelogListEl.innerHTML = '';
      changelogListEl.classList.add('hidden');
      changelogListEl.setAttribute('aria-hidden', 'true');
    }
  } else if (hasHookCenterUpdate) {
    $('#updateTitle').textContent = hc.title || 'Atualização do Hook Center';
    $('#versionBadge').textContent = hc.version ? `v${hc.version}` : 'HOOK CENTER';
    const homeDescriptionCard = $('#updateDescriptionCard');
    const homeDescription = $('#updateDescription');
    if (homeDescriptionCard && homeDescription) {
      showBackendUpdateDescription(hc.notes);
    }
    currentYoutubeWatchUrl = '';
    $('#openVideoModalButton')?.classList.add('hidden');
    const changelogListEl = $('#changelogList');
    if (changelogListEl) {
      changelogListEl.innerHTML = '';
      changelogListEl.classList.add('hidden');
      changelogListEl.setAttribute('aria-hidden', 'true');
    }
  } else {
    currentYoutubeWatchUrl = '';
    $('#openVideoModalButton')?.classList.add('hidden');
    const homeDescriptionCard = $('#updateDescriptionCard');
    if (homeDescriptionCard) {
      homeDescriptionCard.classList.add('hidden');
      homeDescriptionCard.setAttribute('aria-hidden', 'true');
    }
    const homeDescription = $('#updateDescription');
    if (homeDescription) {
      homeDescription.textContent = '';
      homeDescription.style.removeProperty('font-size');
    }
  }

  const homeDownloadButton = $('#downloadButton');
  // Depois que o usuario baixa e instala, o botao Reinstalar some da Home.
  // O botao de tutoriais permanece acima e o texto "VS Hook Instalado:" ocupa no rodape
  // do card o lugar da acao escondida. A reinstalacao passa a ser feita na
  // aba Atualizacoes anteriores.
  const homeCurrentInstalled = state.currentPackageInstalled === true;
  if (homeDownloadButton && !combinedDownloadInProgress) {
    homeDownloadButton.disabled = !hasHomeUpdate;
    homeDownloadButton.textContent = homeCurrentInstalled ? 'Reinstalar' : 'Baixar';
    homeDownloadButton.classList.toggle('reinstall-button', homeCurrentInstalled);
    homeDownloadButton.classList.toggle('hidden', homeCurrentInstalled);
  }
  const homeUpdateCardEl = $('#updateCard');
  if (homeUpdateCardEl) {
    homeUpdateCardEl.classList.toggle('home-installed-final', homeCurrentInstalled);
  }
  if (homeCurrentInstalled) {
    $('#installButton')?.classList.add('hidden');
  }

  if (hasStatusTestUpdate) {
    const update = statusTestUpdate;
    const displayTitle = update.title || `VS Hook ${update.version || ''}`;
    const displayVersion = update.version ? `v${update.version}` : 'VS Hook';
    const statusTitle = $('#statusUpdateTitle');
    if (statusTitle) statusTitle.textContent = displayTitle;
    const statusBadge = $('#statusVersionBadge');
    if (statusBadge) statusBadge.textContent = displayVersion;
    document.querySelectorAll('#statusUpdateInstallCard .description, #statusUpdateDescription').forEach((el) => el.remove());
    const statusDownloadButton = $('#statusDownloadButton');
    if (statusDownloadButton) {
      statusDownloadButton.disabled = testDownloadInProgress ||
        !hasInstallableFiles(update);
      statusDownloadButton.textContent = testDownloadInProgress
        ? 'Baixando...' : 'Baixar';
    }
  } else {
    const statusTitle = $('#statusUpdateTitle');
    if (statusTitle) statusTitle.textContent = 'Atualização disponível';
    const statusBadge = $('#statusVersionBadge');
    if (statusBadge) statusBadge.textContent = 'VS Hook';
    document.querySelectorAll('#statusUpdateInstallCard .description, #statusUpdateDescription').forEach((el) => el.remove());
    const statusDownloadButton = $('#statusDownloadButton');
    if (statusDownloadButton) {
      statusDownloadButton.disabled = true;
      statusDownloadButton.textContent = 'Baixar';
    }
    $('#statusInstallButton')?.classList.add('hidden');
  }

  renderBridgeState(state.bridge);

  const license = state.license || {};
  $('#licenseActive').textContent = license.active ? 'Ativa' : 'Pendente';
  $('#licenseActive').classList.toggle('ok-text', !!license.active);
  $('#licenseDevices').textContent = `${license.devicesUsed || 0} de ${license.maxDevices || 0}`;
  const planCard = $('#licensePlanCard');
  const supportedPlanTypes = new Set(['lifetime', 'monthly', 'annual', 'mixed']);
  const planType = supportedPlanTypes.has(String(license.planType || '').toLowerCase())
    ? String(license.planType).toLowerCase()
    : 'none';
  const subscriptionOverdue = license.subscriptionOverdue === true ||
    /^(overdue|past_due|late|delinquent|unpaid)$/i.test(String(license.subscriptionStatus || '')) ||
    /assinatura[^.]*atras|pagamento[^.]*atras|inadimpl|past[_ -]?due/i.test(String(license.warning || license.message || ''));
  const planDefaults = {
    lifetime: { label: 'Vitalício', description: 'Compra única, sem renovação.' },
    monthly: { label: 'Mensal', description: 'Assinatura com renovação mensal.' },
    annual: { label: 'Anual', description: 'Assinatura com renovação anual.' },
    mixed: { label: 'Mais de um plano', description: 'Esta licença reúne compras de tipos diferentes.' },
    none: { label: 'Não identificado', description: 'Ative ou verifique a licença para consultar seu plano.' }
  };
  if (planCard) {
    planCard.classList.remove('plan-none', 'plan-lifetime', 'plan-monthly', 'plan-annual', 'plan-mixed', 'plan-overdue');
    planCard.classList.add(`plan-${planType}`);
    if (subscriptionOverdue) planCard.classList.add('plan-overdue');
  }
  const regularPlanLabel = license.planLabel || planDefaults[planType].label;
  if ($('#licensePlanLabel')) $('#licensePlanLabel').textContent = subscriptionOverdue
    ? `${regularPlanLabel} — ASSINATURA ATRASADA`
    : regularPlanLabel;
  if ($('#licensePlanDescription')) $('#licensePlanDescription').textContent = subscriptionOverdue
    ? (license.warning || license.message || 'Regularize o pagamento para evitar o bloqueio da licença.')
    : planDefaults[planType].description;
  if (subscriptionOverdue) {
    $('#licenseActive').textContent = license.active ? 'Ativa com atraso' : 'Assinatura atrasada';
    $('#licenseActive').classList.remove('ok-text');
  }
  
  const licenseMessage = license.message || license.warning || '';
  if (licenseMessage) {
    $('#licenseMessage').textContent = licenseMessage;
  } else if (license.active) {
    $('#licenseMessage').textContent = 'Licença ativa.';
  } else if (!$('#licenseMessage').textContent) {
    $('#licenseMessage').textContent = 'Aguardando ativação.';
  }

  renderDevices();
}


async function refreshBridgeState() {

  // Garante que nenhum card de atualização do VS Hook volte a exibir descrição duplicada.
  document.querySelectorAll('#updateCard .description, #updateCard [data-update-description], #updateCard .changelog, #noUpdateCard .description, #statusUpdateInstallCard .description, #statusUpdateDescription').forEach((el) => el.remove());

  try {
    const bridge = await window.hookUpdateCenter.getBridgeState();
    renderBridgeState(bridge);
  } catch (_) {}
}

async function refreshState() {
  renderState(await window.hookUpdateCenter.getState());
}


function getPlatformFilesForUpdate(update) {
  const platformKey = state?.platform === 'darwin' ? 'macos' : 'windows';
  return update?.files?.[platformKey] || {};
}

function hasInstallableFiles(update) {
  const files = getPlatformFilesForUpdate(update);
  if (!files) return false;
  const hasExpectedName = (value, expectedName) => {
    try {
      const filename = decodeURIComponent(new URL(String(value || ''), 'https://local.invalid').pathname.split('/').pop() || '').toLowerCase();
      return filename === expectedName.toLowerCase();
    } catch (_) {
      return false;
    }
  };

  if (state?.platform === 'darwin') {
    return hasExpectedName(files.vshookDylib || files.vshookExtDylib, 'reaper_VSHookExt.dylib');
  }

  return hasExpectedName(files.vshookDll || files.vshookExtDll, 'reaper_VSHookExt.dll');
}

function getInstallerUrlForUpdate(update) {
  const files = getPlatformFilesForUpdate(update);
  const direct = files?.installer || files?.exe || files?.pkg || update?.installerUrl || update?.downloadUrl || '';
  if (String(direct || '').trim()) return String(direct).trim();

  // Atualização direcionada nunca pode herdar o instalador da publicação
  // principal. Sem o link próprio, o botão deve acusar pacote incompleto.
  if (isTestClientUpdate(update)) return '';

  const hookCenter = state?.hookCenterLatest || {};
  const sameCurrentVersion = update?.current === true &&
    String(update?.version || '').trim() &&
    String(update?.version || '').trim() === String(hookCenter?.version || '').trim();
  return sameCurrentVersion ? String(hookCenter?.downloadUrl || '').trim() : '';
}

function hasCompleteInstallablePackage(update) {
  return hasInstallableFiles(update) && Boolean(getInstallerUrlForUpdate(update));
}

function renderPreviousUpdates(updates) {
  const list = $('#previousUpdatesList');
  if (!Array.isArray(updates) || updates.length === 0) {
    list.innerHTML = `
      <div class="card">
        <h2>Nenhuma versão encontrada</h2>
        <p class="muted">Ainda não existem atualizações anteriores disponíveis.</p>
      </div>
    `;
    return;
  }

  list.innerHTML = updates.map((update, index) => {
    const version = escapeHtml(update.version || 'Sem versão');
    const title = escapeHtml(update.title || `VS Hook ${version}`);
    const date = escapeHtml(formatDate(update.publishedAt || update.createdAt));
    const description = escapeHtml(update.description || '');
    const cached = update.cached === true;
    const installed = update.installed === true;
    const current = update.current === true;
    const packageAvailable = cached || hasCompleteInstallablePackage(update);

    return `
      <div class="card previous-update-card">
        <div class="update-header">
          <div>
            <p class="eyebrow">${current ? 'Versão atual' : 'Versão anterior'}</p>
            <h2>${title}</h2>
            <p class="muted">${date}</p>
          </div>
          <span class="badge">v${version}</span>
        </div>
        ${description ? `<p class="description">${description}</p>` : ''}
        <p class="previous-local-status ${cached ? 'is-cached' : ''}">
          ${cached ? 'Salva neste computador' : 'Disponível somente online'}${installed ? ' · instalada' : ''}
        </p>
        <div class="previous-progress-area hidden" aria-live="polite" aria-hidden="true">
          <div class="progress-shell">
            <div class="progress-bar"></div>
          </div>
          <div class="progress-row">
            <span class="previous-progress-text">0%</span>
          </div>
        </div>
        <div class="actions">
          <button class="primary-button previous-install-button${installed ? ' reinstall-button' : ''}" data-index="${index}" ${packageAvailable ? '' : 'disabled'}>${packageAvailable ? (installed ? 'Reinstalar' : 'Instalar') : 'Indisponível'}</button>
          <button class="${cached ? 'danger-button' : 'secondary-button'} previous-cache-button" data-index="${index}" ${packageAvailable ? '' : 'disabled'}>
            ${cached ? 'Remover do meu PC' : packageAvailable ? 'Manter no meu PC' : 'Indisponível'}
          </button>
        </div>
      </div>
    `;
  }).join('');

  list.querySelectorAll('.previous-install-button').forEach((button) => {
    button.addEventListener('click', () => runExclusiveUpdateAction(async () => {
      const index = Number(button.dataset.index);
      const update = updates[index];
      if (!hasCompleteInstallablePackage(update) && update.cached !== true) {
        showModal({ title: 'Versão indisponível', message: 'Não há arquivos disponíveis para esta versão neste sistema.', type: 'error' });
        return;
      }

      try {
        if (!(await ensureLicenseActiveForDownload())) return;
        if (!(await showDownloadDescriptionNotice(update))) return;
        const reinstalling = update.installed === true;
        let source = null;
        if (reinstalling) {
          source = await reinstallSourceModal({
            title: `Reinstalar versão ${update.version || ''}?`,
            computerAvailable: update.cached === true
          });
          if (!source) return;
        } else {
          const confirmed = await confirmModal({
            title: `Instalar versão ${update.version || ''}?`,
            message: update.cached
              ? 'A extensão será instalada e o instalador da Hook Center salvo no computador será aberto.'
              : 'Esta versão será baixada, mantida no computador e depois instalada por completo.',
            type: 'info',
            okText: 'Instalar',
            cancelText: 'Cancelar'
          });
          if (!confirmed) return;
        }
        button.disabled = true;
        button.textContent = reinstalling
          ? (source === 'internet' ? 'Baixando...' : 'Reinstalando...')
          : (update.cached ? 'Instalando...' : 'Baixando...');
        startPreviousProgress(button.closest('.previous-update-card'), button.textContent);
        await window.hookUpdateCenter.installCachedUpdatePackage(
          reinstalling ? { update, source } : { update }
        );
        if (state?.platform === 'darwin') {
          renderState(await window.hookUpdateCenter.getState());
          await loadPreviousUpdates();
          showModal({
            title: reinstalling ? 'Reinstalação pronta' : 'Instalação pronta',
            message: reinstalling
              ? 'A extensão foi reinstalada e o instalador da Hook Center foi aberto.'
              : 'A extensão foi instalada e o instalador da Hook Center foi aberto.',
            type: 'success'
          });
        }
      } catch (error) {
        const reinstalling = update.installed === true;
        showModal({
          title: reinstalling ? 'Erro ao reinstalar' : 'Erro ao instalar',
          message: friendlyError(error, reinstalling
            ? 'Não foi possível reinstalar esta versão.'
            : 'Não foi possível instalar esta versão.'),
          type: 'error'
        });
      } finally {
        stopPreviousProgress();
        button.disabled = false;
        button.textContent = update.installed === true ? 'Reinstalar' : 'Instalar';
      }
    }));
  });

  list.querySelectorAll('.previous-cache-button').forEach((button) => {
    button.addEventListener('click', () => runExclusiveUpdateAction(async () => {
      const index = Number(button.dataset.index);
      const update = updates[index];
      try {
        if (update.cached) {
          const confirmed = await confirmModal({
            title: 'Remover esta versão do computador?',
            message: 'Se remover do PC, pode ser que esta atualização não esteja disponível para baixar novamente.',
            type: 'warning',
            okText: 'Remover do meu PC',
            cancelText: 'Cancelar'
          });
          if (!confirmed) return;
          button.disabled = true;
          button.textContent = 'Removendo...';
          await window.hookUpdateCenter.removeCachedUpdatePackage({ update });
        } else {
          if (!hasCompleteInstallablePackage(update)) {
            showModal({ title: 'Versão indisponível', message: 'Esta versão não possui a extensão e o instalador compatíveis com este sistema.', type: 'error' });
            return;
          }
          if (!(await ensureLicenseActiveForDownload())) return;
          button.disabled = true;
          button.textContent = 'Baixando...';
          startPreviousProgress(button.closest('.previous-update-card'), 'Baixando...');
          await window.hookUpdateCenter.cacheUpdatePackage({ update });
        }
        renderState(await window.hookUpdateCenter.getState());
        await loadPreviousUpdates();
      } catch (error) {
        showModal({
          title: update.cached ? 'Erro ao remover' : 'Erro ao guardar',
          message: friendlyError(error, update.cached ? 'Não foi possível remover esta versão do computador.' : 'Não foi possível guardar esta versão no computador.'),
          type: 'error'
        });
      } finally {
        stopPreviousProgress();
        button.disabled = false;
      }
    }));
  });
}

async function loadPreviousUpdates() {
  const button = $('#refreshPreviousButton');
  try {
    button.disabled = true;
    button.textContent = 'Verificando...';
    const result = await window.hookUpdateCenter.getPreviousUpdates();
    if (result.ok === false) {
      showModal({
        title: 'Histórico indisponível',
        message: friendlyError(result.error || '', 'Não foi possível carregar as atualizações anteriores.'),
        type: 'error'
      });
    }
    renderPreviousUpdates(result.updates || []);
  } catch (error) {
    showModal({ title: 'Erro ao carregar versões', message: friendlyError(error, 'Não foi possível carregar as atualizações anteriores.'), type: 'error' });
  } finally {
    button.disabled = false;
    button.textContent = 'Carregar versões';
  }
}


function setupSidebarToggle() {
  const shell = document.querySelector('.app-shell');
  const sidebar = document.querySelector('.sidebar');
  if (shell) shell.classList.remove('sidebar-open');
  document.body.classList.remove('sidebar-open');
  if (sidebar) sidebar.removeAttribute('aria-hidden');
}

function setupPurchaseFieldVisibility() {
  $$('[data-sensitive-input]').forEach((button) => {
    const input = document.getElementById(button.dataset.sensitiveInput || '');
    if (!input) return;
    button.addEventListener('click', () => {
      const visible = input.type !== 'password';
      input.type = visible
        ? 'password'
        : (button.dataset.visibleType || 'text');
      const nowVisible = !visible;
      button.classList.toggle('is-visible', nowVisible);
      button.setAttribute('aria-pressed', String(nowVisible));
      const label = nowVisible
        ? `Ocultar ${button.dataset.visibleType === 'email' ? 'e-mail' : 'CPF ou CNPJ'}`
        : `Mostrar ${button.dataset.visibleType === 'email' ? 'e-mail' : 'CPF ou CNPJ'}`;
      button.setAttribute('aria-label', label);
      button.title = label;
      input.focus();
    });
  });
}


async function init() {
  configurePlatformSpecificTools();
  setupSidebarToggle();
  setupPurchaseFieldVisibility();
  setupAccountAccess();
  window.addEventListener('resize', fitUpdateDescriptionText);
  const updateDescriptionCard = $('#updateDescriptionCard');
  if (updateDescriptionCard && typeof ResizeObserver === 'function') {
    updateDescriptionResizeObserver = new ResizeObserver(fitUpdateDescriptionText);
    updateDescriptionResizeObserver.observe(updateDescriptionCard);
  }
  $$('[data-lyrics-config-slot]').forEach((button) => {
    button.addEventListener('click', () => setLyricsConfigSlot(button.dataset.lyricsConfigSlot));
  });
  setLyricsConfigSlot(selectedLyricsConfigSlot);
  [1, 2].forEach((slot) => {
    $$(`[data-lyrics-preset-slot="${slot}"]`).forEach((button) => {
      button.classList.toggle('preset-selected', button.dataset.lyricsPreset === selectedLyricsPresets[slot]);
    });
  });
  $$('.lyrics-preset-button').forEach((button) => {
    button.addEventListener('click', async () => {
      try { await applyLyricsPreset(button.dataset.lyricsPresetSlot, button.dataset.lyricsPreset); }
      catch (error) { showModal({ title: 'Teleprompt', message: friendlyError(error, 'Não foi possível aplicar o preset.'), type: 'error' }); }
    });
  });
  await refreshState();
  setupChatHook();
  refreshChatHook(true).catch(() => {});

  $('#modalOkButton').addEventListener('click', () => {
    if (modalLocked) return;
    if (pendingModalRequest) {
      settleModal(pendingModalRequest.okValue);
      return;
    }
    hideModal();
  });
  $('#modalAlternativeButton')?.addEventListener('click', (event) => {
    if (modalLocked) return;
    if (event.currentTarget.disabled) return;
    if (pendingModalRequest) {
      settleModal(pendingModalRequest.alternativeValue);
      return;
    }
    hideModal();
  });
  $('#modalCancelButton').addEventListener('click', () => {
    if (modalLocked) return;
    if (pendingModalRequest) {
      settleModal(pendingModalRequest.cancelValue);
      return;
    }
    hideModal();
  });
  $('#appModal').addEventListener('click', (event) => {
    if (!modalLocked && event.target.id === 'appModal') hideModal();
  });
  $('#releaseNotesReadContinue')?.addEventListener('click', () => closeReleaseNotesReadModal(true));
  $('#releaseNotesReadCancel')?.addEventListener('click', () => closeReleaseNotesReadModal(false));
  $('#releaseNotesReadModal')?.addEventListener('click', (event) => {
    if (event.target.id === 'releaseNotesReadModal') closeReleaseNotesReadModal(false);
  });
  ['wheel', 'touchstart', 'pointerdown'].forEach((eventName) => {
    $('#releaseNotesReadContent')?.addEventListener(eventName, stopReleaseNotesScrollHint, { passive: true });
  });
  $('#supportQrModal')?.addEventListener('click', (event) => { if (event.target.id === 'supportQrModal') closeSupportQrModal(); });
  $('#supportQrCloseButton')?.addEventListener('click', closeSupportQrModal);
  $('#openTechnicalNoticeModalButton')?.addEventListener('click', openTechnicalNoticeModal);
  $('#openRecadosModalButton')?.addEventListener('click', openRecadosModal);
  $('#closeTechnicalNoticeModalButton')?.addEventListener('click', closeTechnicalNoticeModal);
  $('#closeTechnicalNoticeModalSecondaryButton')?.addEventListener('click', closeTechnicalNoticeModal);
  $('#closeRecadosModalButton')?.addEventListener('click', closeRecadosModal);
  $('#closeRecadosModalSecondaryButton')?.addEventListener('click', exitRecadosModal);
  $('#technicalNoticeModal')?.addEventListener('click', (event) => {
    if (event.target.id === 'technicalNoticeModal') closeTechnicalNoticeModal();
  });
  $('#recadosModal')?.addEventListener('click', (event) => {
    if (event.target.id === 'recadosModal') closeRecadosModal();
  });
  $$('[data-recados-slot]').forEach((button) => {
    button.addEventListener('click', () => selectHubRecadosSlot(button.dataset.recadosSlot));
  });
  $('#editRecadosTemplateButton')?.addEventListener('click', toggleHubRecadosTemplateEdit);
  $('#toggleRecadosPinButton')?.addEventListener('click', async () => {
    const input = $('#recadosDraftInput');
    if (input) {
      if (recadosHubSelectedSlot === 'global') recadosHubGlobalDraft = input.value;
      else if (recadosHubEditingTemplate) recadosHubTemplates[Number(recadosHubSelectedSlot)] = input.value;
    }
    const nextPinned = !recadosHubPinned;
    try {
      if (recadosHubNoticeActive) {
        const result = await window.hookUpdateCenter.setRecadosNoticePinned({ pinned: nextPinned });
        recadosHubExpiresAt = Number(result?.notice?.expiresAt || 0);
        recadosHubRemainingMs = Math.max(0, Number(result?.notice?.pausedRemainingMs || 0));
      }
      recadosHubPinned = nextPinned;
      if (recadosHubNoticeActive) updateHubRecadosCountdown();
      else $('#recadosModalStatus').textContent = '';
    } catch (error) {
      $('#recadosModalStatus').textContent = friendlyError(error, 'Não foi possível alterar o recado.');
    }
    syncHubRecadosModal();
  });
  $('#sendRecadosButton')?.addEventListener('click', async () => {
    const text = String($('#recadosDraftInput')?.value || '').trim();
    if (!text) { $('#recadosModalStatus').textContent = 'Digite um recado antes de enviar.'; return; }
    try {
      const result = await window.hookUpdateCenter.sendRecadosNotice({ text, pinned: recadosHubPinned });
      recadosHubNoticeActive = result?.ignoredDuePriority !== true;
      recadosHubExpiresAt = Number(result?.notice?.expiresAt || 0);
      recadosHubRemainingMs = Math.max(0, Number(result?.notice?.pausedRemainingMs || 0));
      if (result?.ignoredDuePriority) $('#recadosModalStatus').textContent = 'DIRETOR EM PRIORIDADE';
      else updateHubRecadosCountdown();
    } catch (error) {
      $('#recadosModalStatus').textContent = friendlyError(error, 'Não foi possível enviar o recado.');
    }
  });
  $('#cancelRecadosButton')?.addEventListener('click', async () => {
    try {
      const result = await window.hookUpdateCenter.cancelRecadosNotice();
      recadosHubNoticeActive = false;
      recadosHubExpiresAt = 0;
      recadosHubRemainingMs = 0;
      $('#recadosModalStatus').textContent = result?.ignoredDuePriority ? 'DIRETOR EM PRIORIDADE' : 'RECADO REMOVIDO';
    } catch (error) {
      $('#recadosModalStatus').textContent = friendlyError(error, 'Não foi possível retirar o recado.');
    }
  });
  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape') {
      if (modalLocked) return;
      if (!$('#technicalNoticeModal')?.classList.contains('hidden')) closeTechnicalNoticeModal();
      else if (!$('#recadosModal')?.classList.contains('hidden')) closeRecadosModal();
      else if (!$('#bridgeNetworkModal')?.classList.contains('hidden')) closeBridgeNetworkModal();
      else if (!$('#supportQrModal')?.classList.contains('hidden')) closeSupportQrModal();
      else hideModal();
    }
  });

  $$('.nav-item').forEach((button) => {
    if (button.dataset.view) {
      button.addEventListener('click', () => {
        setView(button.dataset.view);
        if (button.dataset.view === 'previous') loadPreviousUpdates();
        if (button.dataset.view === 'bridge') refreshBridgeState();
        if (button.dataset.view === 'lyrics') refreshLyricsSettings();
        if (button.dataset.view === 'tools') {
          updateHookRenameControls();
          updateCreateProjectControls();
        }
      });
    }
  });

  const openSupport = async () => {
    try {
      const result = await window.hookUpdateCenter.openSupport();
      showSupportQrModal(result || {});
    } catch (error) {
      showModal({
        title: 'Suporte',
        message: 'Suporte indisponível no momento. Tente novamente mais tarde.',
        type: 'error'
      });
    }
  };

  setupToolsSubmenu();
  setupHookRename();
  setupCreateProject();
  setupAddProject();

  window.hookUpdateCenter.onBridgeStatus?.(renderBridgeState);

  $('#supportNavButton')?.addEventListener('click', openSupport);
  $('#restartBridgeButton')?.addEventListener('click', async () => {
    try {
      $('#restartBridgeButton').disabled = true;
      $('#restartBridgeButton').textContent = 'Reiniciando...';
      const bridge = await window.hookUpdateCenter.restartBridge();
      renderBridgeState(bridge);
      showModal({ title: 'Conexão reiniciada', message: 'A conexão via app foi reiniciada com sucesso.', type: 'success' });
    } catch (error) {
      showModal({ title: 'Erro na conexão', message: friendlyError(error, 'Não foi possível reiniciar a conexão via app.'), type: 'error' });
    } finally {
      $('#restartBridgeButton').disabled = false;
      $('#restartBridgeButton').textContent = 'Reiniciar conexão';
    }
  });
  $('#openBridgeNetworkModalButton')?.addEventListener(
    'click', openBridgeNetworkModal);
  $('#closeBridgeNetworkModalButton')?.addEventListener(
    'click', closeBridgeNetworkModal);
  $('#bridgeNetworkModal')?.addEventListener('click', (event) => {
    if (event.target.id === 'bridgeNetworkModal') {
      closeBridgeNetworkModal();
    }
  });
  $('#bridgeNetworkOptions')?.addEventListener('click', (event) => {
    const button =
      event.target.closest('[data-network-ip]');
    if (button) {
      selectBridgeNetworkFromModal(
        button.dataset.networkIp);
    }
  });
  $('#supportButton')?.addEventListener('click', openSupport);

  $('#refreshPreviousButton')?.addEventListener('click', async () => {
    await loadPreviousUpdates();
  });

  $('#openLyricsOneButton')?.addEventListener('click', async () => {
    try {
      await saveLyricsSettingsFromForm(1);
      await window.hookUpdateCenter.openLyricsWindow(1);
      renderState(await window.hookUpdateCenter.getState());
    } catch (error) {
      showModal({ title: 'Teleprompt', message: friendlyError(error, 'Não foi possível alternar o Teleprompt 1.'), type: 'error' });
    }
  });
  $('#openLyricsTwoButton')?.addEventListener('click', async () => {
    try {
      await saveLyricsSettingsFromForm(2);
      await window.hookUpdateCenter.openLyricsWindow(2);
      renderState(await window.hookUpdateCenter.getState());
    } catch (error) {
      showModal({ title: 'Teleprompt', message: friendlyError(error, 'Não foi possível alternar o Teleprompt 2.'), type: 'error' });
    }
  });
  $('#saveLyricsSettingsButton1')?.addEventListener('click', async () => {
    try {
      await saveLyricsSettingsFromForm(1);
      showModal({ title: 'Teleprompt', message: 'A aparência da janela 1 foi salva.', type: 'success' });
    } catch (error) {
      showModal({ title: 'Teleprompt', message: friendlyError(error, 'Não foi possível salvar a aparência.'), type: 'error' });
    }
  });
  $('#saveLyricsSettingsButton2')?.addEventListener('click', async () => {
    try {
      await saveLyricsSettingsFromForm(2);
      showModal({ title: 'Teleprompt', message: 'A aparência da janela 2 foi salva.', type: 'success' });
    } catch (error) {
      showModal({ title: 'Teleprompt', message: friendlyError(error, 'Não foi possível salvar a aparência.'), type: 'error' });
    }
  });
  $('#saveTechnicalNoticeSettingsButton')?.addEventListener('click', async () => {
    try {
      await saveTechnicalNoticeSettingsFromForm();
      closeTechnicalNoticeModal();
    } catch (error) {
      showModal({ title: 'Avisos técnicos', message: friendlyError(error, 'Não foi possível salvar a aparência dos avisos técnicos.'), type: 'error' });
    }
  });
  $('#exportLyricsBackupButton')?.addEventListener('click', async () => {
    try {
      const result = await exportTelepromptBackupFromForm();
      if (result?.cancelled) return;
      showModal({ title: 'Backup do Teleprompt', message: 'Backup exportado com as duas janelas, presets, avisos técnicos e recados salvos.', type: 'success' });
    } catch (error) {
      showModal({ title: 'Backup do Teleprompt', message: friendlyError(error, 'Não foi possível exportar o backup do Teleprompt.'), type: 'error' });
    }
  });
  $('#importLyricsBackupButton')?.addEventListener('click', async () => {
    try {
      const result = await importTelepromptBackupToForm();
      if (result?.cancelled) return;
      showModal({ title: 'Backup do Teleprompt', message: 'Backup importado para as duas janelas do Teleprompt.', type: 'success' });
    } catch (error) {
      showModal({ title: 'Backup do Teleprompt', message: friendlyError(error, 'Não foi possível importar o backup do Teleprompt.'), type: 'error' });
    }
  });
  setupLyricsAutoApply();
  window.hookUpdateCenter.onLyricsSettingsUpdated?.(applyLyricsSettingsToForm);
  window.hookUpdateCenter.onTechnicalNoticeSettingsUpdated?.(applyTechnicalNoticeSettingsToForm);
  window.hookUpdateCenter.onLyricsWindowsStateUpdated?.((windows) => {
    state = { ...(state || {}), lyricsWindows: windows || {} };
    updateLyricsWindowButtons();
  });

  $('#openVideoModalButton')?.addEventListener('click', openUpdateVideoExternally);

  async function runManualUpdateCheck(button, idleText) {
    if (!button) return;
    try {
      button.disabled = true;
      button.textContent = 'Verificando...';
      const result = await window.hookUpdateCenter.checkUpdates();
      renderState(result.state || await window.hookUpdateCenter.getState());
    } catch (error) {
      console.warn('[Hook Center] Verificação manual ignorada:', error?.message || error);
      renderState(await window.hookUpdateCenter.getState());
    } finally {
      button.disabled = false;
      button.textContent = idleText;
    }
  }

  $('#checkButton')?.addEventListener('click', () => {
    runManualUpdateCheck($('#checkButton'), 'Verificar atualização');
  });

  $('#statusCheckUpdateButton')?.addEventListener('click', () => {
    runManualUpdateCheck($('#statusCheckUpdateButton'), 'Verificar atualização');
  });

  $('#downloadButton').addEventListener('click', startCombinedUpdateDownload);
  $('#statusDownloadButton')?.addEventListener('click', () => {
    const testUpdate = isTestClientUpdate(state?.testClientUpdate) ? state.testClientUpdate : null;
    if (!testUpdate) {
      showModal({ title:'Cliente teste', message:'Nenhuma atualização teste disponível para este computador.', type:'info' });
      return;
    }
    startVsHookDownload(testUpdate);
  });
  $('#installButton').addEventListener('click', () => {
    if (directedDownloadReady) {
      installVsHookDownloadedUpdate();
      return;
    }
    installCombinedDownloadedUpdates();
  });
  $('#statusInstallButton')?.addEventListener('click', installVsHookDownloadedUpdate);

  $('#hookCenterLearnButton')?.addEventListener('click', async () => {
    const url = state?.hookCenterLatest?.tutorialUrl || state?.hookCenterLatest?.learnUrl || state?.hookCenterLatest?.videoUrl || '';
    if (!url) return;
    try {
      await window.hookUpdateCenter.openExternal(url);
    } catch (error) {
      showModal({ title: 'VS Hook', message: friendlyError(error, 'Não foi possível abrir o conteúdo.'), type: 'error' });
    }
  });
  $('#hookTutorialsButton')?.addEventListener('click', openHookTutorialsModal);
  $$('[data-hook-tutorial-category]').forEach((button) => button.addEventListener('click', () =>
    renderHookTutorialCategory(button.dataset.hookTutorialCategory)));
  $('#closeHookTutorialsModal')?.addEventListener('click', () => $('#hookTutorialsModal')?.classList.add('hidden'));
  $('#hookTutorialCards')?.addEventListener('click', (event) => {
    const card = event.target.closest('[data-tutorial-url]');
    if (card?.dataset.tutorialUrl) window.hookUpdateCenter.openExternal(card.dataset.tutorialUrl).catch(() => {});
  });

  $('#activateButton').addEventListener('click', async () => {
    try {
      const deviceNameInput = $('#deviceNameInlineInput');
      const deviceName = String(deviceNameInput?.value || '').trim();
      if (!deviceName) {
        if (deviceNameInput) {
          deviceNameInput.classList.add('input-required-error');
          deviceNameInput.focus();
        }
        $('#licenseMessage').textContent = 'Digite o nome deste dispositivo para ativar a licença.';
        return;
      }
      deviceNameInput?.classList.remove('input-required-error');
      const savedName = await window.hookUpdateCenter.setDeviceName({ deviceName });
      if (savedName?.state) state = savedName.state;
      $('#activateButton').disabled = true;
      $('#activateButton').textContent = 'Ativando...';
      $('#licenseMessage').textContent = 'Verificando dados...';

      const result = await window.hookUpdateCenter.activateLicense({});

      renderState(result.state || await window.hookUpdateCenter.getState());
      const msg = result?.result?.message || result?.result?.warning || 'Licença ativada com sucesso.';
      $('#licenseMessage').textContent = msg;
      if (result?.result?.warning) {
        showModal({ title: 'Aviso da assinatura', message: msg, type: 'info' });
      }
    } catch (error) {
      const currentState = await window.hookUpdateCenter.getState().catch(() => null);
      if (currentState?.license?.active) {
        renderState(currentState);
        const activeMsg = 'Licença já está ativa neste computador.';
        $('#licenseMessage').textContent = activeMsg;
        showModal({ title: 'Licença ativa', message: activeMsg, type: 'success' });
      } else {
        const msg = friendlyError(error, 'Não foi possível concluir a ativação. Tente novamente.');
        $('#licenseMessage').textContent = msg;
        const lowerMsg = msg.toLowerCase();
        const title = (lowerMsg.includes('terceiros') || lowerMsg.includes('compartilhamento')) ? 'Alerta de licença' : ((lowerMsg.includes('não foi possível concluir') || lowerMsg.includes('nao foi possivel concluir')) ? 'Não foi possível concluir' : 'Licença não encontrada');
        showModal({ title, message: msg, type: 'error' });
      }
    } finally {
      $('#activateButton').disabled = false;
      $('#activateButton').textContent = 'Ativar licença';
    }
  });

  $('#licenseCheckButton').addEventListener('click', async () => {
    try {
      $('#licenseCheckButton').disabled = true;
      $('#licenseCheckButton').textContent = 'Verificando...';
      const result = await window.hookUpdateCenter.checkLicenseStatus();
      renderState(result.state || await window.hookUpdateCenter.getState());
      const msg = result?.result?.message || result?.result?.warning || (result.active ? 'Licença ativa.' : 'Esta licença não está ativa.');
      $('#licenseMessage').textContent = msg;
      if (result?.result?.warning && result.active) {
        showModal({ title: 'Aviso da assinatura', message: msg, type: 'info' });
      }
      if (!result.active) {
        showModal({
          title: 'Licença não ativa',
          message: msg,
          type: 'error'
        });
      }
    } catch (error) {
      const msg = friendlyError(error, 'Não foi possível verificar a licença.');
      $('#licenseMessage').textContent = msg;
      showModal({ title: 'Não foi possível concluir', message: msg, type: 'error' });
    } finally {
      $('#licenseCheckButton').disabled = false;
      $('#licenseCheckButton').textContent = 'Verificar licença';
    }
  });


  $('#saveDeviceNameButton')?.addEventListener('click', async () => {
    try {
      const value = $('#devicesNameInput')?.value || $('#deviceNameInlineInput')?.value || ''
      const result = await window.hookUpdateCenter.setDeviceName({ deviceName: value })
      renderState(result.state || await window.hookUpdateCenter.getState())
      $('#devicesMessage').textContent = 'Nome do dispositivo salvo.'
    } catch (error) {
      showModal({ title:'Dispositivos', message:friendlyError(error, 'Ocorreu um erro. Contate o suporte.'), type:'error' })
    }
  });

  $('#deviceNameInlineInput')?.addEventListener('change', async () => {
    const value = $('#deviceNameInlineInput')?.value || ''
    if (!value.trim()) return
    try { renderState((await window.hookUpdateCenter.setDeviceName({ deviceName: value })).state || await window.hookUpdateCenter.getState()) } catch (_) {}
  });

  window.hookUpdateCenter.onUpdateStatus(renderState);
  window.hookUpdateCenter.onLicenseStatus((nextState) => {
    renderState(nextState);
    resetChatHookAccountState();
    refreshChatHook(true).catch(() => {});
  });
  // A verificação de atualização não deve abrir popup de erro. Instabilidade de rede/backend fica silenciosa.
  window.hookUpdateCenter.onUpdateError((message) => console.warn('[Hook Center] update-error ignorado:', message));
  window.hookUpdateCenter.onDownloadProgress((progress) => {
    updateVsHookProgress(progress);
  });
}

init().catch((error) => {
  showModal({ title: 'Erro ao iniciar', message: friendlyError(error, 'Não foi possível iniciar o Hook Center.'), type: 'error' });
});


  // VS_HOOK_FIX_PIN_QUICK_LISTENERS
  [1, 2].forEach((slot) => {
    const quick = $(`#lyricsAlwaysOnTopQuick${slot}`);
    if (!quick) return;
    quick.addEventListener('change', async () => {
      const main = $(`#lyricsAlwaysOnTop${slot}`);
      if (main) main.checked = quick.checked === true;
      try {
        await saveLyricsSettingsFromForm(slot);
      } catch (error) {
        setStatus(friendlyError(error, `Não foi possível fixar a janela ${slot}.`), 'error');
      }
    });
  });

  // VS_HOOK_FIX_PIN_MAIN_LISTENERS
  [1, 2].forEach((slot) => {
    const main = $(`#lyricsAlwaysOnTop${slot}`);
    if (!main) return;
    main.addEventListener('change', () => {
      const quick = $(`#lyricsAlwaysOnTopQuick${slot}`);
      if (quick) quick.checked = main.checked === true;
    });
  });
