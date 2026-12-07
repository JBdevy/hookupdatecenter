const fs = require('fs');
const path = require('path');
const { setTimeout: delay } = require('node:timers/promises');
const {
  CREATE_PROJECT_REGION_GAP_SECONDS,
  CREATE_PROJECT_TRACK_GROUPS,
  buildFolderTrackChunk,
  buildItemChunk,
  buildTrackChunk,
  classifyCreateProjectTrack,
  compareTracks,
  createGuid,
  normalizeTrackKey,
  quoteRpp,
  rppNumber,
  resolveCreateProjectTrackGroup
} = require('./create-project');

function parseRppName(line) {
  const value = String(line || '').replace(/^\s*NAME\s+/, '').trim();
  if (!value.startsWith('"')) return value;
  const closingQuote = value.lastIndexOf('"');
  return closingQuote > 0 ? value.slice(1, closingQuote) : value.slice(1);
}

function canonicalExistingTrackKey(trackName) {
  // Numbered internal channels were created to keep simultaneous stems apart.
  // Classifying them as filenames would discard that distinguishing suffix.
  const exact = normalizeTrackKey(trackName);
  if (/^(click|guia|regencia) [1-9]\d*$/.test(exact)) return exact;
  const classification = classifyCreateProjectTrack(`${String(trackName || '')}.wav`);
  return classification.recognized ? classification.key : normalizeTrackKey(trackName);
}

function groupKeyFromFolderName(folderName) {
  const key = normalizeTrackKey(String(folderName || '').replace(/^[#\s]+/, ''));
  const exact = CREATE_PROJECT_TRACK_GROUPS.find((group) => normalizeTrackKey(group.name) === key);
  if (exact) return exact.key;
  if (key === 'guitarra') return 'guitarras';
  if (key === 'sanfona') return 'sanfonas';
  if (key === 'teclado') return 'teclados';
  if (key === 'percussao' || key === 'percussivo') return 'percussivo';
  if (key === 'back-vocal' || key === 'back-vocais' || key === 'backing-vocals') return 'back-vocais';
  return '';
}

// Shared with CatLive's embedded import rules. A category can live in any
// user-named folder, or loose in the arrangement. Resolve only where NEW
// tracks belong; this function never changes existing parents or order.
function existingImportGroupDestination(tracks, groupKey) {
  const named = tracks.find(track => track.isFolder && groupKeyFromFolderName(track.name) === groupKey);
  if (named) return { folderIndex: named.index, anchorIndex: null };
  const members = tracks.filter(track => {
    if (track.isFolder) return false;
    const classification = classifyCreateProjectTrack(`${track.name}.wav`);
    return classification.recognized && resolveCreateProjectTrackGroup(classification.name).key === groupKey;
  });
  const grouped = members.find(track => track.parentIndex != null && tracks.some(folder => folder.index === track.parentIndex && folder.isFolder));
  if (grouped) return { folderIndex: grouped.parentIndex, anchorIndex: null };
  const loose = members.filter(track => track.parentIndex == null);
  return { folderIndex: null, anchorIndex: loose.length ? loose[loose.length - 1].index : null };
}

function parseTopLevelTrackRanges(lines) {
  const tracks = [];
  for (let index = 0; index < lines.length; index += 1) {
    if (!/^  <TRACK(?:\s|$)/.test(lines[index])) continue;
    let end = index + 1;
    while (end < lines.length && !/^  >\s*$/.test(lines[end])) end += 1;
    if (end >= lines.length) throw new Error('O arquivo .rpp possui uma pista incompleta.');
    const headerEnd = Math.min(end, lines.findIndex((line, lineIndex) => lineIndex > index && /^    </.test(line)));
    const safeHeaderEnd = headerEnd < 0 ? end : headerEnd;
    const headerLines = lines.slice(index + 1, safeHeaderEnd);
    const nameLine = headerLines.find((line) => /^    NAME\s+/.test(line));
    const colorLine = headerLines.find((line) => /^    PEAKCOL\s+/.test(line));
    const isBusOffset = headerLines.findIndex((line) => /^    ISBUS\s+/.test(line));
    const isBusLine = isBusOffset >= 0 ? headerLines[isBusOffset] : '    ISBUS 0 0';
    const isBusMatch = isBusLine.match(/^\s*ISBUS\s+(-?\d+)\s+(-?\d+)/);
    const folderDelta = Number(isBusMatch?.[2] || 0);
    tracks.push({
      index: tracks.length,
      start: index,
      end,
      name: nameLine ? parseRppName(nameLine) : `Pista ${tracks.length + 1}`,
      color: Number(colorLine?.match(/^\s*PEAKCOL\s+(-?\d+)/)?.[1]) || 16576,
      isBusLineIndex: isBusOffset >= 0 ? index + 1 + isBusOffset : -1,
      isBusType: Number(isBusMatch?.[1] || 0),
      folderDelta,
      isFolder: folderDelta > 0
    });
    index = end;
  }

  const folderStack = [];
  for (const track of tracks) {
    track.depthBefore = folderStack.length;
    track.parentIndex = folderStack.length ? folderStack[folderStack.length - 1] : null;
    if (track.folderDelta > 0) {
      for (let count = 0; count < track.folderDelta; count += 1) folderStack.push(track.index);
    } else if (track.folderDelta < 0) {
      for (let count = 0; count < Math.abs(track.folderDelta); count += 1) folderStack.pop();
    }
    track.depthAfter = folderStack.length;
  }

  for (const folder of tracks.filter((track) => track.isFolder)) {
    folder.closingTrackIndex = tracks.find((track) =>
      track.index > folder.index && track.depthAfter <= folder.depthBefore)?.index ?? null;
    folder.directChildren = tracks.filter((track) => track.parentIndex === folder.index).map((track) => track.index);
  }
  return tracks;
}

function inspectRppProject(rppText) {
  const text = String(rppText || '');
  if (!text.trimStart().startsWith('<REAPER_PROJECT')) throw new Error('O arquivo selecionado não é um projeto válido do REAPER.');
  const newline = text.includes('\r\n') ? '\r\n' : '\n';
  const lines = text.split(/\r?\n/);
  const tracks = parseTopLevelTrackRanges(lines);
  let timelineEnd = 0;
  let maxMarkerId = 0;
  let maxItemId = 0;
  const regionIds = new Set();

  for (const line of lines) {
    const marker = line.match(/^\s*MARKER\s+(\d+)\s+(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)(.*)$/);
    if (marker) {
      const markerId = Number(marker[1]) || 0;
      const position = Number(marker[2]) || 0;
      maxMarkerId = Math.max(maxMarkerId, markerId);
      timelineEnd = Math.max(timelineEnd, position);
      if (/\sR(?:\s|$)/.test(marker[3])) regionIds.add(markerId);
    }
    const itemId = line.match(/^\s*IID\s+(\d+)/);
    if (itemId) maxItemId = Math.max(maxItemId, Number(itemId[1]) || 0);
  }

  for (const track of tracks) {
    for (let index = track.start + 1; index < track.end; index += 1) {
      if (!/^    <ITEM(?:\s|$)/.test(lines[index])) continue;
      let itemEnd = index + 1;
      while (itemEnd < track.end && !/^    >\s*$/.test(lines[itemEnd])) itemEnd += 1;
      const itemLines = lines.slice(index + 1, itemEnd);
      const position = Number(itemLines.find((line) => /^      POSITION\s+/.test(line))?.trim().split(/\s+/)[1]) || 0;
      const length = Number(itemLines.find((line) => /^      LENGTH\s+/.test(line))?.trim().split(/\s+/)[1]) || 0;
      timelineEnd = Math.max(timelineEnd, position + length);
      index = itemEnd;
    }
  }

  const groupFolders = new Map();
  for (const track of tracks.filter((item) => item.isFolder)) {
    const groupKey = groupKeyFromFolderName(track.name);
    if (groupKey && !groupFolders.has(groupKey)) groupFolders.set(groupKey, track);
  }
  const firstTrackStart = tracks[0]?.start;
  const rootClosingLine = (() => {
    for (let index = lines.length - 1; index >= 0; index -= 1) {
      if (/^>\s*$/.test(lines[index])) return index;
    }
    return lines.length;
  })();

  return {
    text,
    newline,
    lines,
    tracks,
    groupFolders,
    timelineEnd,
    maxMarkerId,
    maxItemId,
    regionCount: regionIds.size,
    markerInsertIndex: Number.isInteger(firstTrackStart) ? firstTrackStart : rootClosingLine,
    rootClosingLine
  };
}

function buildExistingTrackMap(model) {
  const result = new Map();
  for (const track of model.tracks) {
    if (track.isFolder) continue;
    const key = canonicalExistingTrackKey(track.name);
    if (!result.has(key)) result.set(key, track);
    if (!result.has(`custom:${key}`)) result.set(`custom:${key}`, track);
  }
  return result;
}

function shiftIncomingAudit(incomingAudit, appendStart, mediaSequenceOffset) {
  const songs = incomingAudit.songs.map((song, index) => ({
    ...song,
    mediaIndex: mediaSequenceOffset + index,
    start: song.start + appendStart,
    end: song.end + appendStart
  }));
  return {
    ...incomingAudit,
    songs,
    totalDuration: songs.length ? songs[songs.length - 1].end : appendStart
  };
}

function auditAddProjectRpp(rppText, incomingAudit, { projectPath = '' } = {}) {
  if (!incomingAudit?.songs?.length || !incomingAudit?.tracks?.length) {
    throw new Error('A auditoria não possui músicas válidas para adicionar.');
  }
  const model = inspectRppProject(rppText);
  const appendStart = model.timelineEnd > 0
    ? model.timelineEnd + CREATE_PROJECT_REGION_GAP_SECONDS
    : CREATE_PROJECT_REGION_GAP_SECONDS;
  const shifted = shiftIncomingAudit(incomingAudit, appendStart, model.regionCount);
  const existingTracks = buildExistingTrackMap(model);
  const tracks = shifted.tracks.map((track) => {
    const existing = existingTracks.get(track.key);
    const group = resolveCreateProjectTrackGroup(track.name);
    return {
      ...track,
      groupKey: group.key,
      groupName: group.name,
      action: existing ? 'reuse' : 'create',
      existingTrackName: existing?.name || '',
      existingTrackIndex: existing?.index ?? null,
      targetGroupExists: existingImportGroupDestination(model.tracks, group.key).folderIndex != null
    };
  });
  const groups = shifted.groups.map((group) => ({
    ...group,
    tracks: tracks.filter((track) => track.groupKey === group.key)
  }));
  return {
    ...shifted,
    projectPath: projectPath ? path.resolve(projectPath) : '',
    projectFileName: projectPath ? path.basename(projectPath) : '',
    tracks,
    groups,
    existingProjectTrackCount: model.tracks.length,
    existingTimelineEnd: model.timelineEnd,
    appendStart,
    existingRegionCount: model.regionCount,
    reusedTrackCount: tracks.filter((track) => track.action === 'reuse').length,
    newTrackCount: tracks.filter((track) => track.action === 'create').length,
    existingGroupCount: new Set(tracks.filter((track) => track.targetGroupExists).map((track) => track.groupKey)).size
  };
}

function appendLines(target, lines) {
  // A track can contain more lines than V8 accepts as arguments to push().
  for (const line of lines) target.push(line);
}

function addInsertion(insertions, lineIndex, newLines) {
  if (!newLines?.length) return;
  if (!insertions.has(lineIndex)) insertions.set(lineIndex, []);
  appendLines(insertions.get(lineIndex), newLines);
}

function replaceFolderClosingDelta(chunk, folderDelta) {
  return chunk.map((line) => /^    ISBUS\s+2\s+-1\s*$/.test(line)
    ? `    ISBUS 2 ${folderDelta}`
    : line);
}

function buildAddProjectRpp(rppText, audit) {
  if (!audit?.songs?.length || !audit?.tracks?.length) throw new Error('A auditoria do Add Project está vazia.');
  const model = inspectRppProject(rppText);
  const existingTracks = buildExistingTrackMap(model);
  const insertions = new Map();
  const replacements = new Map();
  const itemCounter = { value: model.maxItemId };

  let regionId = model.maxMarkerId;
  const markerLines = [];
  for (const song of audit.songs) {
    regionId += 1;
    markerLines.push(`  MARKER ${regionId} ${rppNumber(song.start)} ${quoteRpp(song.name)} 1 0 1 R ${createGuid()} 0 1`);
    markerLines.push(`  MARKER ${regionId} ${rppNumber(song.end)} "" 1`);
  }
  addInsertion(insertions, model.markerInsertIndex, markerLines);

  const newTracks = [];
  for (const track of audit.tracks) {
    const existing = existingTracks.get(track.key);
    if (!existing) {
      newTracks.push(track);
      continue;
    }
    const itemLines = [];
    for (const song of audit.songs) {
      for (const file of song.files.filter((item) => item.trackKey === track.key)) {
        itemCounter.value += 1;
        itemLines.push(...buildItemChunk(file, song, itemCounter.value));
      }
    }
    addInsertion(insertions, existing.end, itemLines);
  }

  const auditGroups = audit.groups.map((group) => ({
    ...group,
    tracks: newTracks.filter((track) => track.groupKey === group.key).sort(compareTracks)
  })).filter((group) => group.tracks.length);

  // Several categories may already share one folder (e.g. brass, bass and
  // effects in Outros). Insert them together so its closing delta moves once.
  const destinations = new Map();
  const newFolderChunks = [];
  for (const group of auditGroups) {
    const target = existingImportGroupDestination(model.tracks, group.key);
    if (target.folderIndex != null) {
      if (!destinations.has(target.folderIndex)) destinations.set(target.folderIndex, []);
      destinations.get(target.folderIndex).push(...group.tracks);
    } else if (target.anchorIndex != null) {
      const anchor = model.tracks[target.anchorIndex], chunks = [];
      group.tracks.forEach(track => appendLines(chunks, buildTrackChunk(track, audit.songs, itemCounter, anchor.color || group.color, false)));
      addInsertion(insertions, anchor.end + 1, chunks);
    } else {
      const chunks = [...buildFolderTrackChunk(group)];
      group.tracks.forEach((track, index) => {
        appendLines(chunks, buildTrackChunk(track, audit.songs, itemCounter, group.color, index === group.tracks.length - 1));
      });
      appendLines(newFolderChunks, chunks);
    }
  }
  const tailInsertions = new Map();
  for (const [folderIndex, tracks] of destinations) {
    const existingFolder = model.tracks[folderIndex];
    const group = { tracks: tracks.sort(compareTracks), color: existingFolder.color };
    const directChildren = existingFolder.directChildren.map((index) => model.tracks[index]);
    const color = existingFolder.color || group.color;
    const beforeTargets = new Map();
    const tailTracks = [];
    for (const newTrack of group.tracks) {
      const target = directChildren.find((child) => {
        if (child.isFolder) return false;
        const classification = classifyCreateProjectTrack(`${child.name}.wav`);
        const comparableName = classification.recognized ? classification.name : child.name;
        return compareTracks(newTrack, { name: comparableName }) < 0;
      });
      if (!target) tailTracks.push(newTrack);
      else {
        if (!beforeTargets.has(target.start)) beforeTargets.set(target.start, []);
        beforeTargets.get(target.start).push(newTrack);
      }
    }
    for (const [lineIndex, tracks] of beforeTargets) {
      const chunks = [];
      tracks.forEach((track) => appendLines(chunks, buildTrackChunk(track, audit.songs, itemCounter, color, false)));
      addInsertion(insertions, lineIndex, chunks);
    }
    if (tailTracks.length) {
      if (existingFolder.closingTrackIndex == null) {
        // A folder left open at the end of the project has no closing track.
        // Use its last direct level so a trailing subfolder keeps its children.
        const anchor = model.tracks.findLast(track => track.index >= existingFolder.index &&
          track.depthAfter === existingFolder.depthBefore + 1);
        if (anchor) {
          const chunks = [];
          for (const track of tailTracks) {
            appendLines(chunks, buildTrackChunk(track, audit.songs, itemCounter, color, false));
          }
          addInsertion(insertions, anchor.end + 1, chunks);
          continue;
        }
      }
      const closingTrack = model.tracks[existingFolder.closingTrackIndex];
      if (!closingTrack || closingTrack.isBusLineIndex < 0 || closingTrack.folderDelta >= 0) {
        throw new Error(`Não foi possível inserir novas pistas dentro do grupo ${existingFolder.name}.`);
      }
      if (!tailInsertions.has(closingTrack.index)) tailInsertions.set(closingTrack.index, []);
      tailInsertions.get(closingTrack.index).push({ folder: existingFolder, tracks: tailTracks, color });
    }
  }

  // Nested folders can end on the same original track. Keep each closing
  // level until its new children have been inserted, deepest folder first.
  for (const [closingIndex, batches] of tailInsertions) {
    const closingTrack = model.tracks[closingIndex];
    batches.sort((a, b) => b.folder.depthBefore - a.folder.depthBefore);
    const remainingDelta = batches[0].folder.depthBefore + 1 - closingTrack.depthBefore;
    replacements.set(closingTrack.isBusLineIndex, `    ISBUS ${remainingDelta < 0 ? 2 : 0} ${remainingDelta}`);
    const chunks = [];
    batches.forEach((batch, batchIndex) => {
      const nextDepth = batchIndex + 1 < batches.length ? batches[batchIndex + 1].folder.depthBefore + 1 : closingTrack.depthAfter;
      const closingDelta = nextDepth - (batch.folder.depthBefore + 1);
      batch.tracks.forEach((track, index) => {
        const last = index === batch.tracks.length - 1;
        let chunk = buildTrackChunk(track, audit.songs, itemCounter, batch.color, last);
        if (last) chunk = replaceFolderClosingDelta(chunk, closingDelta);
        appendLines(chunks, chunk);
      });
    });
    addInsertion(insertions, closingTrack.end + 1, chunks);
  }

  // New top-level folders must remain outside a group that extends to EOF.
  const openFolder = model.tracks.find(track => track.isFolder && track.closingTrackIndex == null);
  addInsertion(insertions, openFolder?.start ?? model.rootClosingLine, newFolderChunks);

  const recordPathLine = model.lines.findIndex((line) => /^  RECORD_PATH\s+/.test(line));
  if (recordPathLine >= 0) replacements.set(recordPathLine, '  RECORD_PATH "Media" ""');

  const output = [];
  for (let index = 0; index < model.lines.length; index += 1) {
    if (insertions.has(index)) appendLines(output, insertions.get(index));
    output.push(replacements.get(index) ?? model.lines[index]);
  }
  if (insertions.has(model.lines.length)) appendLines(output, insertions.get(model.lines.length));
  return `${output.join(model.newline).replace(/(?:\r?\n)*$/, '')}${model.newline}`;
}

async function writeAddProjectRpp(projectPath, updatedText, initialStat) {
  const directory = path.dirname(projectPath);
  const stagedPath = path.join(directory, `.hook-add-${createGuid()}.tmp`);
  let staged = false;
  try {
    if ((initialStat.mode & 0o222) === 0) {
      throw new Error('O projeto está somente para leitura. Escolha uma cópia editável do arquivo .RPP.');
    }
    const file = await fs.promises.open(stagedPath, 'wx', initialStat.mode & 0o777);
    staged = true;
    try {
      await file.writeFile(updatedText, 'utf8');
      await file.sync();
    } finally {
      await file.close();
    }

    for (const wait of [0, 75, 150, 300]) {
      if (wait) await delay(wait);
      const current = await fs.promises.stat(projectPath).catch(error => {
        if (error.code === 'ENOENT') return null;
        throw error;
      });
      if (!current?.isFile() || current.dev !== initialStat.dev || current.ino !== initialStat.ino ||
          current.size !== initialStat.size || current.mtimeMs !== initialStat.mtimeMs ||
          current.ctimeMs !== initialStat.ctimeMs) {
        throw new Error('O projeto foi alterado enquanto o Add Project trabalhava. Feche o projeto no REAPER e tente novamente.');
      }
      try {
        await fs.promises.rename(stagedPath, projectPath);
        staged = false;
        return;
      } catch (error) {
        const windowsLock = process.platform === 'win32' && ['EBUSY', 'EPERM', 'EACCES'].includes(error.code);
        if (!windowsLock) throw error;
      }
    }
    throw new Error('O Windows bloqueou a gravação do projeto. Feche o projeto no REAPER ou em outro programa e verifique se a pasta permite alterações.');
  } finally {
    if (staged) await fs.promises.unlink(stagedPath).catch(() => {});
  }
}

module.exports = {
  auditAddProjectRpp,
  buildAddProjectRpp,
  canonicalExistingTrackKey,
  inspectRppProject,
  writeAddProjectRpp
};
