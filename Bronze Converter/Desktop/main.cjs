const { app, BrowserWindow, dialog, ipcMain } = require('electron');
const { spawn } = require('node:child_process');
const { createInterface } = require('node:readline');
const fs = require('node:fs');
const { randomUUID } = require('node:crypto');
const path = require('node:path');
const os = require('node:os');

app.setName('Bronze Converter');

let mainWindow;
let native;
let sequence = 0;
let openingPlugins = 0;
let recentPlugins;
let captureDirectory;
let closing = false;
let quitReady = false;
const recentLimit = 10;
const pending = new Map();
const commands = new Set(['state', 'settings', 'plugin', 'editor', 'capture', 'export',
  'reveal', 'cancel', 'select', 'wave', 'loopDetail', 'play', 'seek', 'pause', 'stop', 'detect', 'removeLoop', 'setLoop', 'setSampleEnd', 'map',
  'meter', 'audio', 'midi', 'saveMap', 'loadMap', 'loadNkiMap', 'audioUnits', 'notePreview']);

function nativePath() {
  const binary = process.platform === 'win32' ? 'Bronze Converter.exe' : 'Bronze Converter';
  // No Mac o motor roda dentro do próprio .app: plugins como o Kontakt leem
  // o bundle do host e travam quando ele é um executável solto.
  if (app.isPackaged) return process.platform === 'win32'
    ? path.join(process.resourcesPath, 'native', binary)
    : path.join(process.resourcesPath, 'native', 'Bronze Converter.app', 'Contents', 'MacOS', binary);
  const base = path.join(__dirname, '..', 'build', process.platform === 'win32' ? 'windows' : 'macos',
    'BronzeConverter_artefacts', 'Release');
  return process.platform === 'win32' ? path.join(base, binary)
    : path.join(base, 'Bronze Converter.app', 'Contents', 'MacOS', binary);
}

function rejectAll(error) {
  for (const { reject, timer } of pending.values()) {
    clearTimeout(timer);
    reject(error);
  }
  pending.clear();
  openingPlugins = 0;
}

function startNative() {
  const executable = nativePath();
  if (!fs.existsSync(executable)) throw new Error('O motor nativo do Bronze Converter não está instalado.');
  captureDirectory ??= fs.mkdtempSync(path.join(os.tmpdir(), 'bronze-capture-'));
  const processHandle = spawn(executable, ['--electron-host'], {
    windowsHide: true,
    env: { ...process.env, BRONZE_CAPTURE_DIR: captureDirectory },
    stdio: ['pipe', 'pipe', 'ignore']
  });
  native = processHandle;
  processHandle.stdin.on('error', error => rejectAll(error));
  processHandle.on('error', error => rejectAll(error));
  processHandle.on('exit', () => {
    if (native === processHandle) native = undefined;
    rejectAll(new Error('O motor de áudio foi encerrado.'));
  });
  createInterface({ input: processHandle.stdout }).on('line', line => {
    let response;
    try { response = JSON.parse(line); } catch { return; }
    if (!response || !pending.has(response.id)) return;
    const { resolve, reject, timer, opening } = pending.get(response.id);
    pending.delete(response.id);
    clearTimeout(timer);
    if (opening) openingPlugins--;
    if (response.error) reject(new Error(response.error));
    else resolve(response.result);
  });
}

function request(method, args = {}) {
  if (closing) return Promise.reject(new Error('O Bronze está encerrando.'));
  if (!commands.has(method)) return Promise.reject(new Error('Comando desconhecido.'));
  if (!native) {
    try { startNative(); } catch (error) { return Promise.reject(error); }
  }
  // Abrir um plugin ocupa o motor; enquanto isso, os pedidos periódicos da
  // interface (estado, medidor) esperam em vez de virar "não respondeu".
  const opening = method === 'plugin' || method === 'editor';
  return new Promise((resolve, reject) => {
    const id = ++sequence;
    const expire = () => {
      if (!opening && openingPlugins > 0) {
        pending.get(id).timer = setTimeout(expire, 18000);
        return;
      }
      pending.delete(id);
      if (opening) openingPlugins--;
      reject(new Error(opening
        ? 'O plugin não terminou de abrir em 3 minutos. Tente de novo ou reinicie o Bronze.'
        : 'O motor de áudio não respondeu.'));
    };
    if (opening) openingPlugins++;
    pending.set(id, { resolve, reject, timer: setTimeout(expire, opening ? 180000 : 18000), opening });
    native.stdin.write(JSON.stringify({ method, args, id }) + '\n');
  });
}

function createMainWindow() {
  const win = new BrowserWindow({
    title: 'Bronze Sampler Converter',
    // Tamanho escolhido pelo usuário no Mac: 1290 × 672. O Windows segue em 1226 × 526.
    width: process.platform === 'darwin' ? 1290 : 1226,
    height: process.platform === 'darwin' ? 672 : 526,
    useContentSize: true,
    // Tamanho fixo nas duas plataformas.
    resizable: false,
    maximizable: false,
    fullscreenable: false,
    titleBarStyle: 'hidden',
    ...(process.platform === 'win32'
      ? { titleBarOverlay: { color: '#0c121b', symbolColor: '#e4ecf6', height: 32 } }
      : { trafficLightPosition: { x: 15, y: 15 } }),
    backgroundColor: '#06080c',
    autoHideMenuBar: true,
    show: false,
    webPreferences: {
      preload: path.join(__dirname, 'preload.cjs'),
      additionalArguments: ['--bronze-version=' + app.getVersion()],
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: true
    }
  });
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.webContents.on('will-navigate', event => event.preventDefault());
  win.once('ready-to-show', () => win.show());
  win.loadFile(path.join(__dirname, 'map.html'));
  return win;
}

function isApplicationWindow(webContents) {
  return mainWindow && !mainWindow.isDestroyed() && mainWindow.webContents === webContents;
}

function recentPluginFile() {
  return path.join(app.getPath('userData'), 'recent-plugins.json');
}

// No Mac, um Audio Unit (inclusive AUv3, que não tem arquivo) é aberto pelo identificador.
function isPluginReference(value) {
  return typeof value === 'string' &&
    (path.isAbsolute(value) || (process.platform === 'darwin' && /^AudioUnit:[^\n]{1,200}$/.test(value)));
}

function pluginPathKey(file) {
  if (file.startsWith('AudioUnit:')) return file;
  const normalized = path.normalize(file);
  return process.platform === 'win32' ? normalized.toLowerCase() : normalized;
}

function getRecentPlugins() {
  if (recentPlugins) return recentPlugins;
  try {
    const entries = JSON.parse(fs.readFileSync(recentPluginFile(), 'utf8'));
    const keys = new Set();
    recentPlugins = Array.isArray(entries) ? entries.filter(entry => {
      if (typeof entry?.name !== 'string' || !entry.name.trim() ||
          !isPluginReference(entry.path)) return false;
      const key = pluginPathKey(entry.path);
      if (keys.has(key)) return false;
      keys.add(key);
      return true;
    }).slice(0, recentLimit) : [];
  } catch {
    recentPlugins = [];
  }
  return recentPlugins;
}

function rememberPlugin(name, file) {
  const key = pluginPathKey(file);
  recentPlugins = [{ name, path: file }, ...getRecentPlugins().filter(entry => pluginPathKey(entry.path) !== key)]
    .slice(0, recentLimit);
  const target = recentPluginFile();
  const temporary = target + '.' + randomUUID() + '.tmp';
  try {
    fs.mkdirSync(path.dirname(target), { recursive: true });
    fs.writeFileSync(temporary, JSON.stringify(recentPlugins, null, 2) + '\n', { flag: 'wx' });
    fs.renameSync(temporary, target);
  } catch (error) {
    console.warn('Não foi possível gravar o histórico de plugins.', error.code);
    try { fs.rmSync(temporary, { force: true }); } catch {}
  }
}

// Lista de instrumentos instalados: VST3 nas pastas padrão (Mac e Windows) e,
// no Mac, os Audio Units registrados. Cada VST3 é lido num processo próprio do
// motor (--scan-vst3) e o resultado fica em cache por caminho e data.
let pluginScan;

function vst3Folders() {
  if (process.platform === 'win32') {
    const common = process.env.CommonProgramFiles || 'C:\\Program Files\\Common Files';
    const local = process.env.LOCALAPPDATA ? path.join(process.env.LOCALAPPDATA, 'Programs', 'Common', 'VST3') : null;
    return [path.join(common, 'VST3'), local].filter(Boolean);
  }
  return ['/Library/Audio/Plug-Ins/VST3', path.join(os.homedir(), 'Library', 'Audio', 'Plug-Ins', 'VST3')];
}

async function findVst3(folder, found, depth = 0) {
  let entries;
  try { entries = await fs.promises.readdir(folder, { withFileTypes: true }); } catch { return; }
  for (const entry of entries) {
    const full = path.join(folder, entry.name);
    if (entry.name.toLowerCase().endsWith('.vst3')) found.push(full);
    else if (entry.isDirectory() && depth < 4) await findVst3(full, found, depth + 1);
  }
}

function scanVst3(file) {
  return new Promise(resolve => {
    let output = '';
    let child;
    try {
      child = spawn(nativePath(), ['--scan-vst3'], {
        windowsHide: true,
        env: { ...process.env, BRONZE_SCAN_PATH: file },
        stdio: ['ignore', 'pipe', 'ignore']
      });
    } catch { resolve({ failed: true }); return; }
    const timer = setTimeout(() => child.kill(), 30000);
    child.stdout.on('data', chunk => { output += chunk; });
    child.on('error', () => {});
    child.on('close', () => {
      clearTimeout(timer);
      try {
        const result = JSON.parse(output.trim().split('\n').pop());
        resolve(result.error || typeof result.name !== 'string' ? { failed: true }
          : { name: result.name, vendor: String(result.vendor || ''), instrument: result.instrument === true });
      } catch { resolve({ failed: true }); }
    });
  });
}

function pluginCacheFile() {
  return path.join(app.getPath('userData'), 'plugin-cache.json');
}

async function installedPlugins(refresh) {
  let cache = {};
  if (!refresh) {
    try { cache = JSON.parse(await fs.promises.readFile(pluginCacheFile(), 'utf8')) || {}; } catch {}
  }
  const files = [];
  for (const folder of vst3Folders()) await findVst3(folder, files);
  const next = {};
  const pending = [];
  for (const file of files) {
    let stamp = 0;
    try { stamp = (await fs.promises.stat(file)).mtimeMs; } catch { continue; }
    const cached = cache[file];
    if (cached && cached.stamp === stamp) next[file] = cached;
    else pending.push({ file, stamp });
  }
  // Até 3 leituras ao mesmo tempo.
  const workers = Array.from({ length: Math.min(3, pending.length) }, async () => {
    for (let item = pending.shift(); item; item = pending.shift())
      next[item.file] = { stamp: item.stamp, ...(await scanVst3(item.file)) };
  });
  await Promise.all(workers);
  try {
    await fs.promises.mkdir(app.getPath('userData'), { recursive: true });
    await fs.promises.writeFile(pluginCacheFile(), JSON.stringify(next) + '\n');
  } catch {}
  const list = Object.entries(next)
    .filter(([, entry]) => !entry.failed && entry.instrument)
    .map(([file, entry]) => ({ name: entry.name, vendor: entry.vendor, format: 'VST3', path: file }));
  if (process.platform === 'darwin') {
    try {
      for (const unit of await request('audioUnits'))
        list.push({ name: unit.name, vendor: '', format: 'AU', path: unit.identifier });
    } catch {}
  }
  return list.sort((a, b) => a.name.localeCompare(b.name, 'pt-BR', { numeric: true, sensitivity: 'base' })
    || a.format.localeCompare(b.format));
}

ipcMain.handle('bronze:plugins', async (event, refresh) => {
  if (!isApplicationWindow(event.sender)) throw new Error('Janela desconhecida.');
  if (!pluginScan || refresh) pluginScan = installedPlugins(refresh === true).finally(() => { pluginScan = undefined; });
  return pluginScan;
});

ipcMain.handle('bronze:request', async (event, method, args) => {
  if (!isApplicationWindow(event.sender)) throw new Error('Janela desconhecida.');
  if (method === 'loadNkiMap') throw new Error('Escolha o arquivo pelo botão Map NKI.');
  const result = await request(method, args);
  if (method === 'plugin' && args?.openEditor && !result?.busy && result?.plugin &&
      isPluginReference(args.path) && result.pluginPath === args.path) {
    rememberPlugin(result.plugin, args.path);
  }
  return result;
});
ipcMain.handle('bronze:recent-plugins', event => {
  if (!isApplicationWindow(event.sender)) throw new Error('Janela desconhecida.');
  return getRecentPlugins();
});
ipcMain.handle('bronze:project', async (event, action) => {
  if (!isApplicationWindow(event.sender)) throw new Error('Janela desconhecida.');
  const parent = BrowserWindow.fromWebContents(event.sender);
  if (action === 'openNki') {
    const result = await dialog.showOpenDialog(parent, {
      title: 'Importar mapa NKI',
      properties: ['openFile'],
      filters: [{ name: 'Instrumento Kontakt', extensions: ['nki'] }]
    });
    if (result.canceled) return null;
    return request('loadNkiMap', { path: result.filePaths[0] });
  }
  const filters = [{ name: 'Mapa Bronze', extensions: ['Bz'] }];
  if (action === 'open') {
    const result = await dialog.showOpenDialog(parent, { title: 'Importar mapa .Bz', properties: ['openFile'], filters });
    if (result.canceled) return null;
    const file = result.filePaths[0];
    if (path.extname(file).toLowerCase() !== '.bz') throw new Error('Selecione um arquivo .Bz.');
    const handle = await fs.promises.open(file);
    try {
      const maxSize = 4 * 1024 * 1024;
      if ((await handle.stat()).size > maxSize) throw new Error('O arquivo .Bz excede 4 MB.');
      const buffer = Buffer.alloc(maxSize + 1);
      let bytesRead = 0;
      while (bytesRead < buffer.length) {
        const read = await handle.read(buffer, bytesRead, buffer.length - bytesRead, bytesRead);
        if (read.bytesRead === 0) break;
        bytesRead += read.bytesRead;
      }
      if (bytesRead > maxSize) throw new Error('O arquivo .Bz excede 4 MB.');
      let project;
      try { project = JSON.parse(buffer.toString('utf8', 0, bytesRead)); }
      catch { throw new Error('O arquivo .Bz não contém um mapa válido.'); }
      return await request('loadMap', project);
    } finally {
      await handle.close();
    }
  }
  if (action !== 'save') throw new Error('Operação desconhecida.');
  const result = await dialog.showSaveDialog(parent, { title: 'Salvar mapa .Bz', defaultPath: 'Mapa.Bz', filters });
  if (result.canceled) return null;
  const file = path.extname(result.filePath).toLowerCase() === '.bz' ? result.filePath : result.filePath + '.Bz';
  const project = await request('saveMap');
  const temporary = file + '.' + randomUUID() + '.tmp';
  try {
    await fs.promises.writeFile(temporary, JSON.stringify(project, null, 2) + '\n', { flag: 'wx' });
    await fs.promises.rename(temporary, file);
  } finally {
    await fs.promises.rm(temporary, { force: true });
  }
  return { saved: path.basename(file) };
});
// A última pasta de exportação, para o próximo "Exportar" já abrir nela.
function exportFolderFile() {
  return path.join(app.getPath('userData'), 'export-folder.json');
}

async function lastExportFolder() {
  try {
    const { folder } = JSON.parse(await fs.promises.readFile(exportFolderFile(), 'utf8'));
    if (typeof folder === 'string' && path.isAbsolute(folder) && (await fs.promises.stat(folder)).isDirectory())
      return folder;
  } catch {
    // Primeira exportação, arquivo ilegível ou pasta apagada: o sistema escolhe.
  }
  return undefined;
}

async function rememberExportFolder(folder) {
  try {
    await fs.promises.mkdir(app.getPath('userData'), { recursive: true });
    await fs.promises.writeFile(exportFolderFile(), JSON.stringify({ folder }) + '\n');
  } catch {
    // Lembrar a pasta é conveniência; a exportação segue mesmo assim.
  }
}

ipcMain.handle('bronze:choose', async (event, kind) => {
  if (!isApplicationWindow(event.sender)) throw new Error('Janela desconhecida.');
  const folder = kind === 'folder' || kind === 'pluginBundle';
  const exporting = kind === 'folder';
  const result = await dialog.showOpenDialog(BrowserWindow.fromWebContents(event.sender), {
    title: exporting ? 'Destino da exportação' : 'Escolha um instrumento',
    defaultPath: exporting ? await lastExportFolder() : undefined,
    properties: folder ? ['openDirectory', 'createDirectory'] : ['openFile'],
    filters: folder ? undefined : [{ name: 'Instrumentos',
      extensions: process.platform === 'darwin' ? ['vst3', 'component'] : ['vst3', 'dll'] }]
  });
  if (result.canceled) return '';
  if (exporting) await rememberExportFolder(result.filePaths[0]);
  return result.filePaths[0];
});

app.whenReady().then(() => {
  mainWindow = createMainWindow();
  mainWindow.on('close', closeWithCleanup);
});
app.on('window-all-closed', () => app.quit());
app.on('before-quit', closeWithCleanup);

function closeWithCleanup(event) {
  if (quitReady || (!native && !captureDirectory)) return;
  event.preventDefault();
  if (closing) return;
  closing = true;
  void cleanupAndQuit();
}

function showCleanup(progress, message) {
  if (mainWindow && !mainWindow.isDestroyed())
    mainWindow.webContents.send('bronze:cleanup-progress', { progress, message });
}

function stopNative() {
  const handle = native;
  if (!handle || handle.exitCode !== null || handle.signalCode !== null) return Promise.resolve();
  return new Promise(resolve => {
    const timeout = setTimeout(() => handle.kill(), 20000);
    handle.once('close', () => {
      clearTimeout(timeout);
      resolve();
    });
    handle.stdin.end(JSON.stringify({ method: 'shutdown' }) + '\n');
  });
}

async function cleanupAndQuit() {
  showCleanup(0.15, 'Encerrando a captura e o motor de áudio…');
  try {
    await stopNative();
    showCleanup(0.65, 'Apagando os arquivos temporários…');
    if (captureDirectory)
      await fs.promises.rm(captureDirectory, { force: true, recursive: true, maxRetries: 4, retryDelay: 150 });
    showCleanup(1, 'Limpeza concluída.');
    await new Promise(resolve => setTimeout(resolve, 220));
  } catch {
    await dialog.showMessageBox({
      type: 'warning',
      title: 'Limpeza dos arquivos temporários',
      message: 'O Bronze não conseguiu apagar todos os arquivos temporários.',
      detail: captureDirectory
    });
  } finally {
    quitReady = true;
    app.quit();
  }
}
