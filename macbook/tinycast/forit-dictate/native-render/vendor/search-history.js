"use strict";
// Shared helpers are prepended to each command by build.sh. No app database,
// process helpers, recording controls, remote requests or history fallback.
const fs = require("fs");
const path = require("path");
const os = require("os");
const { TextDecoder } = require("util");

const MAX_SNAPSHOT_BYTES = 8 * 1024 * 1024;
const HISTORY_FILE = path.join(os.homedir(), "Library/Application Support/io.forit.dictate/Integrations/Tinycast/history-v1.json");

class HistoryError extends Error {
  constructor(code) { super(code); this.name = "HistoryError"; this.code = code; }
}
function rejectHistory(code) { throw new HistoryError(code); }
function isRecord(value) { return value !== null && typeof value === "object" && !Array.isArray(value); }
function exactKeys(value, keys) {
  return isRecord(value) && Object.keys(value).length === keys.length && keys.every((key) => Object.prototype.hasOwnProperty.call(value, key));
}

// Accept real ISO-8601 UTC instants (Z), including up to nanosecond precision.
// Compare their normalized strings so sub-millisecond dates do not become ties.
function utcInstant(value) {
  if (typeof value !== "string") rejectHistory("malformed");
  const match = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?Z$/.exec(value);
  if (!match) rejectHistory("malformed");
  const date = new Date(value);
  if (!Number.isFinite(date.getTime()) || date.toISOString().slice(0, 19) !== match[1]) rejectHistory("malformed");
  return { date, order: `${match[1]}.${(match[2] || "").padEnd(9, "0")}Z` };
}

function parseSnapshot(raw) {
  let snapshot;
  try { snapshot = JSON.parse(raw); } catch (_) { rejectHistory("malformed"); }
  if (!isRecord(snapshot)) rejectHistory("malformed");
  if (snapshot.schemaVersion !== 1) rejectHistory("unsupported");
  if (!exactKeys(snapshot, ["schemaVersion", "updatedAt", "truncated", "entries"]) || typeof snapshot.truncated !== "boolean" || !Array.isArray(snapshot.entries)) rejectHistory("malformed");
  const updated = utcInstant(snapshot.updatedAt);
  const seen = new Set();
  const entries = snapshot.entries.map((entry) => {
    if (!exactKeys(entry, ["id", "timestamp", "text", "rawText", "duration"]) ||
        typeof entry.id !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(entry.id) ||
        typeof entry.text !== "string" || !entry.text.trim() || typeof entry.rawText !== "string" ||
        typeof entry.duration !== "number" || !Number.isFinite(entry.duration) || entry.duration < 0) rejectHistory("malformed");
    const id = entry.id.toLowerCase();
    if (seen.has(id)) rejectHistory("malformed");
    seen.add(id);
    const instant = utcInstant(entry.timestamp);
    return { ...entry, id, date: instant.date, order: instant.order };
  });
  entries.sort((a, b) => a.order === b.order ? (a.id < b.id ? -1 : a.id > b.id ? 1 : 0) : (a.order > b.order ? -1 : 1));
  return { updatedAt: snapshot.updatedAt, updatedDate: updated.date, truncated: snapshot.truncated, entries };
}

function sameSnapshotFile(before, after) {
  // Tinycast's stat reports birthtime/mode but not dev/ino; Node reports both.
  return after.isFile() && ["size", "mtimeMs", "ctimeMs", "birthtimeMs", "mode", "dev", "ino"]
    .every((key) => before[key] === after[key]);
}

function loadSnapshot(filename = HISTORY_FILE) {
  let fd;
  try {
    // Tinycast 0.12.1 provides statSync(path), open/read/close, but no fstatSync.
    // Compare the path across open/read and reject detectable changes. A retained
    // descriptor may still yield a complete prior snapshot after an atomic replace;
    // pathname metadata alone cannot promise the latest file identity.
    const descriptorStat = typeof fs.fstatSync === "function";
    const pathBefore = descriptorStat ? null : fs.statSync(filename);
    if (pathBefore && !pathBefore.isFile()) rejectHistory("unreadable");
    if (pathBefore && pathBefore.size > MAX_SNAPSHOT_BYTES) rejectHistory("oversize");
    fd = fs.openSync(filename, "r");
    const before = descriptorStat ? fs.fstatSync(fd) : fs.statSync(filename);
    if (pathBefore && !sameSnapshotFile(pathBefore, before)) rejectHistory("changed");
    if (!before.isFile()) rejectHistory("unreadable");
    if (before.size > MAX_SNAPSHOT_BYTES) rejectHistory("oversize");
    // One sentinel byte detects growth after the size check without an unbounded read.
    const bytes = Buffer.alloc(MAX_SNAPSHOT_BYTES + 1);
    let used = 0;
    while (used < bytes.length) {
      const count = fs.readSync(fd, bytes, used, bytes.length - used, null);
      if (!count) break;
      used += count;
    }
    if (used > MAX_SNAPSHOT_BYTES) rejectHistory("oversize");
    const after = descriptorStat ? fs.fstatSync(fd) : fs.statSync(filename);
    if (!sameSnapshotFile(before, after) || used !== after.size) rejectHistory("changed");
    let text;
    try { text = new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, used)); }
    catch (_) { rejectHistory("malformed"); }
    return parseSnapshot(text);
  } catch (error) {
    if (error instanceof HistoryError) throw error;
    throw new HistoryError(error && error.code === "ENOENT" ? "missing" : "unreadable");
  } finally {
    if (fd !== undefined) fs.closeSync(fd);
  }
}

function historyMessage(error) {
  const messages = {
    missing: "ForIT Dictate history is not available yet. Update the app and try again.",
    unreadable: "ForIT Dictate history could not be read. Open the app and try Refresh.",
    malformed: "ForIT Dictate history could not be loaded. Update the app and try Refresh.",
    unsupported: "Update ForIT Dictate and this extension to matching versions.",
    oversize: "History is too large for this extension. Update ForIT Dictate and try again.",
    changed: "ForIT Dictate history changed while loading. Refresh to try again.",
  };
  return error instanceof HistoryError && messages[error.code] || "ForIT Dictate history is unavailable. Refresh to try again.";
}
function coverageLabel(snapshot) {
  const count = snapshot.entries.length;
  return `${count} available dictation${count === 1 ? "" : "s"}${snapshot.truncated ? " — size-limited; some dictations not included" : ""}`;
}
function firstLine(text, max = 90) {
  const line = text.replace(/\s+/g, " ").trim();
  return line.length > max ? line.slice(0, max - 1) + "…" : line;
}
function fullDateLabel(date) { return date.toLocaleString(); }
function matches(entry, query) {
  const haystack = `${entry.text}\n${entry.rawText}\n${entry.timestamp}\n${fullDateLabel(entry.date)}`.toLowerCase();
  return query.toLowerCase().trim().split(/\s+/).filter(Boolean).every((word) => haystack.includes(word));
}
function plainMarkdown(text) {
  // Dictated Markdown must not become remote images in a history preview.
  return text.replace(/[\\`*_{}\[\]()#+.!>|~\-]/g, "\\$&").replace(/</g, "&lt;");
}
function detailMarkdown(entry) {
  const text = plainMarkdown(entry.text);
  return entry.rawText.trim() && entry.rawText !== entry.text
    ? `${text}\n\n---\n\n**Raw transcript (original)**\n\n${plainMarkdown(entry.rawText)}` : text;
}
async function hud(api, message) {
  if (typeof api.showHUD === "function") await api.showHUD(message);
}
async function copyText(api, text, original = false) {
  try { await api.Clipboard.copy(text); }
  catch (_) { await hud(api, "Copy did not finish. Try again."); return "copy-unconfirmed"; }
  await hud(api, original ? "Copied original ForIT Dictate transcript." : "Copied ForIT Dictate dictation.");
  return "copied";
}
async function copyFallback(api, text, message) {
  try { await api.Clipboard.copy(text); }
  catch (_) { await hud(api, "Could not confirm paste or copy. Try again."); return "copy-unconfirmed"; }
  await hud(api, message);
  return "copied";
}
async function pasteText(api, text) {
  try {
    if (typeof api.closeMainWindow !== "function") throw new Error("unavailable");
    await api.closeMainWindow({ clearRootSearch: true });
  } catch (_) {
    return copyFallback(api, text, "Could not close Tinycast. Copied dictation; close it and press Command+V.");
  }
  if (!api.Clipboard || typeof api.Clipboard.paste !== "function") {
    return copyFallback(api, text, "Copied dictation. Press Command+V to paste.");
  }
  try { await api.Clipboard.paste(text); return "pasted"; }
  catch (_) { return copyFallback(api, text, "Paste could not be confirmed. Copied dictation; paste manually if needed."); }
}
async function runLatest(api, action, loader = loadSnapshot) {
  let snapshot;
  try { snapshot = loader(); }
  catch (error) { await hud(api, historyMessage(error)); return "history-unavailable"; }
  const latest = snapshot.entries[0];
  if (!latest) {
    await hud(api, snapshot.truncated ? "Size-limited history: some dictations are not included; none are available here." : "No completed dictations available.");
    return "empty";
  }
  return action === "paste" ? pasteText(api, latest.text) : copyText(api, latest.text);
}

module.exports = { MAX_SNAPSHOT_BYTES, HISTORY_FILE, HistoryError, utcInstant, parseSnapshot, loadSnapshot,
  historyMessage, coverageLabel, firstLine, fullDateLabel, matches, detailMarkdown, copyText, pasteText, runLatest };
const React = require("react");
const api = require("@raycast/api");
const h = React.createElement;
const { List, ActionPanel, Action, Icon } = api;

function SearchHistory() {
  const [snapshot, setSnapshot] = React.useState(null);
  const [error, setError] = React.useState("");
  const [loading, setLoading] = React.useState(true);
  const [search, setSearch] = React.useState("");
  function refresh() {
    setLoading(true);
    try { setSnapshot(loadSnapshot()); setError(""); }
    catch (failure) { setSnapshot(null); setError(historyMessage(failure)); }
    finally { setLoading(false); }
  }
  React.useEffect(refresh, []);
  const entries = snapshot ? snapshot.entries.filter((entry) => matches(entry, search)) : [];
  const refreshAction = h(Action, { title: "Refresh", icon: Icon.ArrowClockwise,
    shortcut: { modifiers: ["cmd"], key: "r" }, onAction: refresh });
  const coverage = snapshot ? coverageLabel(snapshot) : "";
  return h(List, { navigationTitle: snapshot && snapshot.truncated ? "ForIT Dictate History (Limited)" : "ForIT Dictate History",
    isLoading: loading, isShowingDetail: entries.length > 0, filtering: false,
    onSearchTextChange: setSearch, searchBarPlaceholder: "Search dictations or dates" },
    entries.length ? h(List.Section, { title: "Dictation History", subtitle: coverage }, entries.map((entry) => h(List.Item, {
      key: entry.id, id: entry.id, title: firstLine(entry.text), icon: Icon.Text,
      accessories: [{ text: fullDateLabel(entry.date), tooltip: entry.timestamp }],
      detail: h(List.Item.Detail, { markdown: detailMarkdown(entry), metadata: h(List.Item.Detail.Metadata, null,
        h(List.Item.Detail.Metadata.Label, { title: "Dictated", text: fullDateLabel(entry.date) }),
        h(List.Item.Detail.Metadata.Label, { title: "UTC date", text: entry.timestamp }),
        h(List.Item.Detail.Metadata.Label, { title: "Duration", text: `${entry.duration}s` }),
        h(List.Item.Detail.Metadata.Label, { title: "Coverage", text: coverage }),
        h(List.Item.Detail.Metadata.Label, { title: "History updated", text: fullDateLabel(snapshot.updatedDate) })) }),
      actions: h(ActionPanel, null,
        h(Action, { title: "Paste Dictation", onAction: () => pasteText(api, entry.text) }),
        h(Action, { title: "Copy Dictation", shortcut: { modifiers: ["cmd"], key: "c" }, onAction: () => copyText(api, entry.text) }),
        entry.rawText.trim() && entry.rawText !== entry.text
          ? h(Action, { title: "Copy Raw Transcript (Original)", shortcut: { modifiers: ["cmd", "shift"], key: "c" }, onAction: () => copyText(api, entry.rawText, true) }) : null,
        refreshAction),
    }))) : h(List.EmptyView, { title: error ? "History Unavailable" : loading ? "Loading History" : snapshot && snapshot.entries.length ? "No Dictation Matches" : snapshot && snapshot.truncated ? "History Is Size-Limited" : "No Dictations Available",
      description: error || `${coverage}${coverage ? ". " : ""}${snapshot && snapshot.entries.length ? "Try different words or a date." : "Try Refresh after dictating with ForIT Dictate."}`,
      icon: Icon.Microphone, actions: h(ActionPanel, null, refreshAction) }));
}
module.exports.default = SearchHistory;
