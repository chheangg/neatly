# Trying Neatly

Thanks for testing. Neatly tidies your Downloads and Desktop: it gives files real names and puts them where
similar files already live. It runs entirely on your Mac. **It never deletes or overwrites anything, and
every change can be undone.**

## You need

- A Mac with Apple silicon (M1 or later) on macOS 26
- Apple Intelligence turned on (System Settings → Apple Intelligence & Siri) for the smart part.
  Without it Neatly still works, with simpler rules.

## Install

1. Open `Neatly-x.y.z.dmg` and drag Neatly to Applications.
2. Open Neatly. If macOS says it can't check it for malware: open **System Settings → Privacy & Security**,
   scroll down, click **Open Anyway** next to Neatly. (Only needed once, and only for test builds.)
3. Pick which folders to watch and a starting style. When macOS asks whether Neatly may access your
   Downloads / Desktop / Documents, choose **Allow**.
4. Choose **Preview Tidy** to see what it would do before anything moves, or **Only New Files**.

## Using it

- Neatly does what it's sure about by itself. Everything else waits in **Suggestions**: approve what you
  like, uncheck what you don't (it won't ask again).
- **Activity** shows every change and why. **Undo All** puts the last batch back.
- **Rules** holds the preset (the defaults) and your own rules. Presets are files you can edit and share.
- Move a file somewhere else after Neatly placed it, and it learns from that.

## Please send back

On the **Rules** page, under *How Neatly is doing*, click **Test**, then **Copy Results**, and paste it to
me. It's numbers only, with no file or folder names. Also tell me the moment it did something dumb (a
screenshot of the Activity row helps).

## Stop or remove

Pause it from the menu bar icon. To remove: quit Neatly, run `/Applications/Neatly.app/Contents/Helpers/neatly uninstall`
in Terminal, then delete the app. Your files stay exactly where they are.
