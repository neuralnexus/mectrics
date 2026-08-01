# Privacy

Mectrics collects no analytics, telemetry, identifiers, or crash reports. System
metrics stay on the Mac and are stored locally only for the features the user enables.

The app does not send hardware information, usage data, metric history, container metadata,
or alert settings to any server. It makes exactly one kind of external network request: an
update check against the published appcast, and only when the user chooses **Check for
Updates…**. Automatic update checks are disabled.

The optional Containers module talks only to Docker's local Unix-domain socket. It has no
TCP fallback, does not invoke the Docker CLI or credential helpers, and does not prompt for
credentials. Container names, labels, project metadata, and local project paths are held in
memory for the popover; they are not written to widget snapshots, diagnostics, application
logs, or the Attention Log.

Widget snapshots, the Attention Log, and application logs are stored locally in the
app's container or Application Support directory. Files leave the app only when the user
picks a save location for an Attention Log or diagnostics export, and both are plain text
the user can preview before saving.
