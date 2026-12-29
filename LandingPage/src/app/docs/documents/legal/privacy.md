# Privacy Policy

This policy explains what stays on your device, what FlowDown sends, who receives it, and how you can stop that or delete your data. It covers the FlowDown app, including its keyboard, its translation, and its Shortcuts actions.

## In Short

- **We do not collect your data.** FlowDown has no account of its own, no analytics, no ads, and no tracking. The app does not send us your conversations, recordings, keys, or settings.
- **Your content goes directly to the services you use.** When you use a cloud model or another online service, FlowDown sends your content from your device to that service. It does not pass through servers of ours.
- **Your data is stored on your device**, and in your own iCloud if you turn on iCloud Sync.

## What Is Stored on Your Device

- **Conversations and settings**: Your conversations with their images and files, your models, MCP servers, chat templates, and settings are stored on your device. They can be part of your device backup.
- **API keys**: API keys and custom headers for models and MCP servers are stored in the system Keychain. If you use iCloud Keychain, Apple syncs them to your other devices, whether or not iCloud Sync is on. So that the keyboard and translation can use your models, a copy of the keys and custom headers of your models is also kept on your device, in a storage area set aside for FlowDown.
- **Connected accounts**: Sign-in tokens and authorization tokens are stored only in this device's Keychain and are never synced to iCloud.
- **Files app**: On iPhone and iPad, your conversations and models also appear under FlowDown in the Files app, without keys or sign-in tokens. The files of connected accounts include the account ID and email address. People who can use your device and apps you open these files with can read them.
- **Logs**: FlowDown keeps technical logs on your device to help find problems. They leave your device only if you share them. Check them for private information first.
- **Exported files**: Models and MCP servers you export contain their keys. Share these files only with people you trust.

## What Is Sent, and Who Receives It

### Cloud Models

- When you send a message to a cloud model, the service that runs it receives your message, the earlier messages in the conversation, your additional prompt and chat template, the images, files, and audio you added, and the results of the tools you used. By default it also receives the app's name, the current date and time, your time zone, and your language and region.
- FlowDown also uses the same model on its own to name a conversation and to shorten one that has become too long for the model.
- FlowDown does not include cloud model services. You connect the services you want to use, with your own API or an existing account.
- Some services, such as OpenRouter and OpenCode, pass your content on to the company that runs the model you chose.

### Local Models and Apple Intelligence

- Local models and on-device Apple Intelligence run on your device. Your content is not sent to a model service.
- Private Cloud Compute runs on Apple's servers. When it is used, your content is sent to Apple. On devices that support it, translation and Shortcuts can use it when you have not chosen a model. You can turn it off in FlowDown.

### Connected Accounts

- Connecting an existing account or subscription is optional and does not create a FlowDown account. When you add an account, FlowDown first explains that your messages, pictures, and files are sent to that provider, and you decide whether to continue. You sign in with the provider, and your messages, attachments, and sign-in requests go directly from your device to that provider.
- Some providers also receive an account ID, a device ID, or your system version, because their service asks for it.

### Keyboard and Dictation

- The keyboard records only while you dictate. By default, the system's speech recognition turns your recording into text. If your device cannot do this by itself, for example because a language is not available on it, Apple may process the audio. The same applies to dictation in FlowDown.
- If you choose another service for speech to text, such as ChatGPT, the recording is sent directly to that service.
- When you tap Tidy or Translate, the text you just dictated or selected is sent to the model you chose for the keyboard. If you have not chosen a model, or chose on-device Apple Intelligence, the text does not leave your device.
- When you choose another service for the keyboard, FlowDown asks for your consent first, separately for recordings and for text, once for each service.
- The keyboard does not send anything else you type.
- A recording stays on your device until its text has been inserted, so that you can try again if something goes wrong. It is deleted when you cancel it or record again. If it is more than a day old, it is deleted the next time you open the keyboard or start FlowDown. Text that is waiting to be inserted is also kept on your device for a short time. If FlowDown records for the keyboard, the text is also copied to the clipboard.

### Translation in Other Apps

- When you translate text with FlowDown in another app, that text, the target language, and your additional prompt are sent as soon as the translation opens. They go to the model you chose there or, if you have not chosen one or it no longer exists, to the first model in the list. FlowDown does not save the text or the translation.

### Shortcuts and Links

- Shortcuts actions that use a model or turn speech into text send the text, images, audio, files, or conversation you give them to the model or service chosen in the action. If none is chosen, FlowDown uses the conversation's model, your default model, or the first one available, and for speech the service you chose for the keyboard. It does not ask again before sending.
- If the model runs on your device, your content is not sent to a model service.
- A link or another app can open FlowDown with a message. That message is then sent to your model without asking again.

### Tools

Tools are off until you turn them on. You can turn off single tools under **Settings → Tools**. Tools run only when the model asks for them, and their results are sent to the model you are using and stay in the conversation.

- **Calendar, reminders, and location**: FlowDown needs your permission in the system and asks before each use, unless you turn off Require Confirmation. To find your address, your location is also sent to Apple.
- **Web Reader**: The model can open web pages without asking you. The page is loaded from your device, so the website can see your IP address. The same applies when you add a web page to a message yourself. FlowDown does not keep cookies from it.
- **Advanced Features**: This is off by default. It lets the model run small scripts that can do what FlowDown itself can: read your other conversations, read, change, and delete your files in FlowDown, change settings, and reach the internet. FlowDown asks before each run, unless you turn off Require Confirmation.
- **MCP servers**: FlowDown connects only to servers that are turned on. A server you add is on right away. Even if tools are off, FlowDown contacts them when the app starts, when you send a message, and when you test a server or sign in. It sends the app's name and version together with the key or sign-in you set up. When the model uses a tool from a server, that server receives what the model passes to it, which can include parts of your conversation. FlowDown asks before each use, unless you turn off Require Confirmation.

### Other Connections

- **Downloading models**: Hugging Face or ModelScope receives your search terms and your downloads.
- **HTML preview**: A page you preview can load content from the websites it refers to.
- **Sharing models with another app**: Another app can ask FlowDown for your models. They are shared, including their keys, only after you choose them and confirm.
- **Updates**: The Mac version from outside the App Store asks GitHub for a new version when you check for updates. If you choose Download, it downloads the new version from GitHub.

Every service your device connects to can see your IP address.

## iCloud Sync

- iCloud Sync is off by default. When it is on, your conversations with their images and files, your models, your MCP servers, your chat templates, and details of your connected accounts are stored in your own iCloud. These details include the account ID, the email address or account name, and the list of models, but no sign-in tokens.
- We cannot access your iCloud.
- If the address of an MCP server contains a key, that key is saved with the server's settings and syncs with them.
- Turning off iCloud Sync stops syncing. It does not delete what is already in iCloud.

## Third Parties

- We do not sell your data or give it to anyone. FlowDown contains no analytics, advertising, or tracking code from third parties.
- The services you choose handle what they receive under their own terms and privacy policies. They may store it, and some may use it to improve their services. We cannot control this, so connect only services you trust to protect your data.

## Keeping and Deleting Your Data

Your data is kept until you delete it.

- **One conversation**: Deleting a conversation also deletes its images and files. If iCloud Sync is on, it is deleted from iCloud and your other devices too.
- **Erase All Data**, under **Settings → Data → Maintenance**, deletes your conversations, models, connected accounts, and other data and keeps your settings, except those of the keyboard. If iCloud Sync is on, this also applies to iCloud and your other devices. If it is off, data already in iCloud and keys in the system Keychain stay there.
- **Reset**, in the same place, deletes FlowDown's data on this device and restores the default settings. The keys of your models and MCP servers stay in the system Keychain, because your other devices may still use them. To delete the data in iCloud and these keys as well, choose **Reset and Delete iCloud Data** while iCloud Sync is on. If you have never used iCloud Sync, delete your models and MCP servers one by one before you reset, which also deletes their keys.
- **What these two options keep**: Files you put into the FlowDown folder in the Files app yourself stay there until you delete them. After a deletion with iCloud Sync, only the IDs and times of deleted items may remain in iCloud, so that your other devices delete them too. Data of FlowDown 5 and earlier is an exception, see below.
- **Logs and drafts**: **Clean Up**, in the same place, deletes logs, temporary files, and unsent drafts.
- **Connected accounts**: **Remove Account** deletes the account, its models, and its sign-in. For ChatGPT, FlowDown also signs out with OpenAI. For other providers, you can end the access in your account there.
- **Before you delete the app**: Deleting the app does not delete what is in your iCloud or Keychain. Use the options above first.
- **What you have already sent**: Content a service has received can only be deleted by that service. Please contact it directly.

## Withdrawing Your Permission

You can change your mind at any time:

- Turn off access to the microphone, speech recognition, calendar, reminders, location, local network, or camera, and Full Access for the keyboard, in the system's Settings.
- In FlowDown's keyboard settings, set Speech to Text back to System Voice, or change the model to on-device Apple Intelligence. If your device does not support Apple Intelligence, delete the model or remove its account.
- Turn off tools, MCP servers, or iCloud Sync, delete a model, or remove a connected account.

FlowDown then no longer uses what you turned off or removed.

## When You Contact Us

- If you write to us, we receive your email address and what you send, such as logs or screenshots. We use it only to help you and delete it afterward. We never ask for your passwords or keys.
- Our GitHub and Discord are public. Please do not post private information or logs there.
- If you share crash data with developers in the system's settings, or test FlowDown with TestFlight, Apple may send us crash reports and your feedback.
- Our website, flowdown.ai, is delivered and protected by Cloudflare, which processes technical data such as your IP address and gives us anonymous statistics.

## FlowDown 5 and Earlier

Some features in this policy exist only in FlowDown 6 and later. In FlowDown 5 and earlier, API keys are saved with the model on your device and, if iCloud Sync is on, in your own iCloud. After you update to FlowDown 6, the data of the earlier version stays on your device and in iCloud. To delete it from your device and from iCloud, use **Delete Old Data** under **Settings → Data → Maintenance**, after all of it has been moved to FlowDown 6 and before you reset. The other options do not delete it from iCloud.

## Changes to This Policy

If we change this policy, we publish the new version in the app and on our website with a new date.

## Contact Us

If you have questions about this policy or your data, write to flowdownapp@qaq.wiki or contact us in the app.

Last updated: December 29, 2026
