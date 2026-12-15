// Pi replays tool patches in chronological order. Keep only the last declaration
// of each scoped tool, and none if its last change was a removal. Never edit the log.
export function currentToolDeclarations(messages, scoped, enabled = scoped) {
  const pending = new Set(enabled);
  let request;
  for (let i = messages.length - 1; i >= 0; i--) {
    const message = messages[i];
    if (message.role !== "system") continue;
    // In a replacement patch the addition supersedes the removal.
    for (const field of ["toolsAdded", "toolsRemoved"]) {
      const tools = message[field];
      if (!tools?.some(t => scoped.has(t.name))) continue;
      const kept = tools.filter(({ name }) =>
        !scoped.has(name) || (pending.delete(name) && field === "toolsAdded"));
      if (kept.length === tools.length) continue;
      request ??= messages.slice();
      request[i] = { ...request[i], [field]: kept };
    }
  }
  return request ?? messages;
}
