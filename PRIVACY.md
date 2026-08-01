# Privacy

Mectrics collects no analytics, telemetry, identifiers, or crash reports. System
metrics stay on the Mac and are stored locally only for the features the user enables.

The app does not send hardware information, usage data, metric history, or alert
settings to any server. It makes exactly one kind of network request: an update check
against the published appcast, and only when the user chooses **Check for Updates…**.
Automatic update checks are disabled.

Widget snapshots, the Attention Log, and application logs are stored locally in the
app's container or Application Support directory. Files leave the app only when the user
picks a save location for an Attention Log or diagnostics export, and both are plain text
the user can preview before saving.

## Coding subscription limits

AI limit monitoring never signs in to a provider, reads OAuth tokens or browser sessions,
or makes a provider request. A provider is supported only when its own client offers a
documented passive local handoff.

When the user explicitly configures the copied Claude Code status-line command, it sends
Mectrics the same local JSON payload Claude Code already generates after a response.
Mectrics immediately discards the raw payload and stores only the provider identifier,
5-hour and 7-day percentages, their reset times, and when they were observed. Account
identity, session and prompt IDs, model details, repository and transcript paths, token
counts, and credentials are not extracted or retained and are never included in widgets,
diagnostics, logs, or exports.
