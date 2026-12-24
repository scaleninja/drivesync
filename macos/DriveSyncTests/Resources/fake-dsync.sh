#!/bin/bash
# Test launcher for a fake dsync. The App Sandbox only lets a process execute files inside its
# own bundle, so tests point SyncSession at this script (copied into the test bundle) and put the
# behaviour they want in a temp script named by DSYNC_FAKE_SCRIPT.
exec /bin/bash "${DSYNC_FAKE_SCRIPT:?DSYNC_FAKE_SCRIPT not set}" "$@"
