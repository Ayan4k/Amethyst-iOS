# Amethyst Setup — for new users

## Install Amethyst

1. Download **SideInstaller** from this website:
   https://sideinstaller.net/install.html
2. After installing SideInstaller, open it and install the **nightly** version of **LiveContainer + SideStore**.
3. Come back and download the **Amethyst IPA** from here: [Releases](https://github.com/Ayan4k/Amethyst-iOS/releases)
4. Install Amethyst inside **LiveContainer**.

First time opening Amethyst? Open **Setup** (the first item in the sidebar). It has two things: **Memory Limit** and **JIT setup**.

## 1. Memory Limit (Increased Memory Limit)

1. Go to **Setup → Memory Limit**.
2. Sign in with your Apple ID and enter the two-factor code when asked.
3. Choose the app you installed: **Amethyst** if installed on its own, or **LiveContainer** if you run Amethyst inside LiveContainer.
4. Tap **Enable** and wait for the confirmation that Apple accepted the change.
5. Reinstall that same app — Amethyst or LiveContainer — from SideStore so the new provisioning profile is applied.
6. Reopen Amethyst, go back to **Setup → Memory Limit**, and check that it shows **Enabled**.

Already enabled on your device? Then there's nothing to do here — this is for new installs.

## 2. JIT setup

Go to **Setup → JIT setup** and follow the on-screen steps for the built-in StikJIT setup.
