# Data, Sync & Reset

Where FlowDown keeps your data, how to export it, and how to move or delete it safely.

## Where Your Data Is Stored

- With iCloud Sync off, your data stays on your device. Each conversation is its own file.
- With iCloud Sync on, your conversations with their images and files, your model and MCP server settings, and your chat templates are stored in your own iCloud.
- API keys and MCP server headers are stored in the system Keychain. If you use iCloud Keychain, Apple syncs them to your other devices, whether or not iCloud Sync is on.
- If the address of an MCP server contains a key, that key is saved with the server's settings and syncs with them.

On iPhone and iPad, FlowDown also appears in the Files app. If you delete a conversation there, it is deleted in FlowDown, too.

## Turn iCloud Sync On or Off

Go to **Settings → Data → iCloud Sync**. iCloud Sync is off by default. It needs iCloud Drive, so turn on iCloud Drive in the system settings first.

- When you turn it on, the data on this device is merged with the data in your iCloud.
- When you turn it off, your data is copied to this device. The data in iCloud is not deleted. Items that have not finished downloading are not copied; turn iCloud Sync back on while online to see them.

### If Something Does Not Sync

1. Look at the bottom of the sidebar. It shows what is syncing, or what is stopping it, such as full iCloud storage.
2. Check that you are signed in to iCloud and that iCloud Drive is on.
3. Check that all your devices have FlowDown 6.0 or later. It does not sync with earlier versions.

## Export Your Data

FlowDown 6.0 has no **Export Database** or **Import Database**. You can export items one by one:

- **Conversations**: In the conversation menu, choose **Export Conversation File** to save the whole conversation. You can open the file in FlowDown again, also on another device. **Export Document** saves it as Markdown or plain text.
- **Models, MCP servers, and chat templates**: Use **Export Model**, **Export Server**, or **Export Template**. Exported cloud models and MCP servers contain your API keys and headers.

## Update from FlowDown 5

The first time you open FlowDown 6.0, it shows **Update FlowDown Data**. Choose **Continue** to move your conversations, models, MCP servers, and templates to the new format.

- Your earlier data is not changed. It stays on your device until you delete it, so your history takes up about twice the space until then.
- FlowDown 6.0 does not sync with earlier versions. Update all your devices around the same time.
- If your earlier database is damaged, FlowDown moves everything it can still read and tells you what is missing.
- Only FlowDown 5 can open a database that you exported from FlowDown 5. If you want one, export it before you update.
- You can go back to 5.4.4 as long as you have not used **Delete Old Data**, **Erase All Data**, or **Reset**. Anything you wrote in 6.0 will not be there.

Two options are under **Settings → Data → Maintenance**:

- **Migrate Data** checks your earlier data again and adds anything that is missing.
- **Delete Old Data** removes the earlier data from this device and from iCloud. Devices that still use an earlier version can no longer see it. Use it only after all your devices have been updated and nothing is missing.

## Reset & Risk Warnings

- Destructive actions live in **Settings → Data → Maintenance**:
  - **Clean Up** clears the cache, temporary files and unsent drafts. Conversations and settings stay.
  - **Erase All Data** deletes all conversations, models and other data but keeps settings. It also deletes the data of the earlier version. With iCloud Sync on, the data is also deleted on your other devices.
  - **Reset** deletes all data on this device and restores default settings, then closes the app. With iCloud Sync on, choose **Reset and Delete iCloud Data** to also delete the data in iCloud.
- These actions cannot be undone. Export what you want to keep first.
- **Reset** does not remove API keys from iCloud Keychain. **Reset and Delete iCloud Data** does.

## Recommendations

- Before switching devices without iCloud Sync, export what you want to keep.
- Remove credentials before sharing exported models or MCP servers.
- After a reset, check whether iCloud Sync is on before you add new data.
