# Data Backup & Reset

Centralize backup, export, and reset guidance so you can safely move or wipe data.

## Export a Backup

- Use **Settings → Data → Export Database** to save your full chat history and cloud model configurations.
- Use **Import Database** on the same page to restore it. Restoring replaces all local data with the imported backup.

## Reset & Risk Warnings

- Destructive actions live in **Settings → Data → Maintenance**:
  - **Clean Up** clears the cache, temporary files and unsent drafts. Conversations and settings stay.
  - **Erase All Data** deletes all conversations, memories, models and other data but keeps settings. With iCloud Sync on, the data is also deleted on your other devices.
  - **Reset** deletes all data on this device and restores default settings, then closes the app. With iCloud Sync on, choose **Reset and Delete iCloud Data** to also delete the data in iCloud.
- These actions cannot be undone. Always export first.
- For sync issues, try toggling iCloud Sync off and on. To start over everywhere, use **Reset and Delete iCloud Data**.

![Reset confirmation dialog](../../../res/screenshots/imgs/data-management-and-editing-reset-confirmation.png)

## Recommendations

- Before upgrading TestFlight or switching devices, export the database.
- Remove credentials before sharing backups.
- After resets, verify the iCloud Sync toggle before re-enabling sync.
