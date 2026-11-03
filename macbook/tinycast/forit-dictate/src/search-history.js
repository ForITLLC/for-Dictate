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
