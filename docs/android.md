# Kore on Android

The phone app shows the chats on your Mac and your boxes over KoreNet. It needs Android 12 or later.

## In a chat

- The composer's draft is shared with the chat on your Mac or box: what you type on one shows on the other. Pictures are shared too. A picture you add on the phone shows in the chat's composer there, and one pasted there shows here as a thumbnail. Each picture crosses the network once, and removing it anywhere removes it everywhere.
- Raising a chat's mode asks for your fingerprint. With it, the phone can raise a chat up to its CLI's top mode, Full access (Claude's bypass mode, Codex's Full access). A chat you reopen from the phone in Full access stays in Full access.
- Arsenal's Device isn't turned on from the phone. It's turned on at the Mac, with Touch ID.
- A box chat's ⋮ menu sets a reminder (15 min to tomorrow 9:00). When it comes, the chat's row shows a dot until you clear it or send a message in it. Reminders never show in History.

## A box's windows

- The phone lays out a box's windows as the Mac does: a tab's menu moves it up or down, groups it and attaches it to a board, a long-press on a board's title closes it (its chats go back to tabs, still open), and the box's screen reopens a closed window. Every Mac and phone sees the change. A box from before 0.3.14 gets these from each Mac, as before.
- A box chat's Finished or Failed is news until you see the chat on any Mac or phone: opening it on the phone tells the box, and the alert goes on every device that raised it.
- While a box is out of reach, a message to one of its chats waits for it a day and shows as queued. Moving, grouping, closing, reopening, rolling back and reminders are refused at once with "out of reach", so nothing lands on a layout that changed meanwhile.

## Install

Download `kore.apk` from the [latest release](https://github.com/SoumilB7/kore/releases/latest) and open it. Android asks you to allow installs from your browser once.

Every release APK is signed with one certificate. Its SHA-256 is:

```
E9:18:81:D1:CA:84:81:1C:F5:34:3A:F6:B8:FD:51:2C:ED:66:0C:C8:76:C5:15:D4:E4:F6:E0:C5:C6:F1:89:6F
```

`apksigner verify --print-certs kore.apk` prints the same value for a genuine APK.

## Updates

- The app checks the latest release when it opens, at most once a day. A newer version shows in Settings.
- Before Android's installer sees an update, the app checks three things:
  - `SHA256SUMS` is signed with Kore's release key, which is compiled into the app;
  - the downloaded `kore.apk` matches its hash in `SHA256SUMS`;
  - the APK is signed with this app's certificate and with the release certificate above.
- An older version is never offered.
- An app built and signed with a debug key doesn't update from a release. Uninstall it, then install the release APK; later updates install in place.
