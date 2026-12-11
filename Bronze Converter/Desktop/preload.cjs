const { contextBridge, ipcRenderer, webUtils } = require('electron');

contextBridge.exposeInMainWorld('bronze', {
  request: (method, args) => ipcRenderer.invoke('bronze:request', method, args),
  choose: kind => ipcRenderer.invoke('bronze:choose', kind),
  recentPlugins: () => ipcRenderer.invoke('bronze:recent-plugins'),
  installedPlugins: refresh => ipcRenderer.invoke('bronze:plugins', refresh === true),
  onCleanup: listener => ipcRenderer.on('bronze:cleanup-progress', (_event, update) => listener(update)),
  project: action => ipcRenderer.invoke('bronze:project', action),
  pathFor: file => webUtils.getPathForFile(file),
  platform: process.platform,
  version: (process.argv.find(arg => arg.startsWith('--bronze-version=')) || '').slice(17)
});
