<div align="center">

<img src="Natives/Assets.xcassets/AppIcon-Light.appiconset/1024x1024.png" width="112" height="112" alt="Amethyst">

# Amethyst Setup

[![Latest release](https://img.shields.io/github/v/release/Ayan4k/Amethyst-iOS?style=for-the-badge&color=8b5cf6&label=release&cacheSeconds=3600)](https://github.com/Ayan4k/Amethyst-iOS/releases)
![iOS](https://img.shields.io/badge/iOS-supported-black?style=for-the-badge&logo=apple)
![Minecraft Java](https://img.shields.io/badge/Minecraft-Java_Edition-44bd32?style=for-the-badge)

</div>

---

## 📥 Install Amethyst

1. 🌐 Download **SideInstaller** from this website:
   https://sideinstaller.net/install.html
2. 📦 After installing SideInstaller, open it and install the **nightly** version of **LiveContainer + SideStore**.
3. ⬇️ Come back and download the **Amethyst IPA** from here: [Releases](https://github.com/Ayan4k/Amethyst-iOS/releases)
4. 📱 Install Amethyst inside **LiveContainer**.

> [!IMPORTANT]
> Make sure you install the **nightly** version of **LiveContainer + SideStore** in step 2.

---

👋 First time opening Amethyst? Open **Setup** (the first item in the sidebar). It has two things: **Memory Limit** and **JIT setup**.

## 🧠 1. Memory Limit (Increased Memory Limit)

1. 🛠️ Go to **Setup → Memory Limit**.
2. 🔐 Sign in with your Apple ID and enter the two-factor code when asked.
3. 🎯 Choose the app you installed: **Amethyst** if installed on its own, or **LiveContainer** if you run Amethyst inside LiveContainer.
4. ✅ Tap **Enable** and wait for the confirmation that Apple accepted the change.
5. 🔄 Reinstall that same app — Amethyst or LiveContainer — from SideStore so the new provisioning profile is applied.
6. 🎉 Reopen Amethyst, go back to **Setup → Memory Limit**, and check that it shows **Enabled**.

> [!NOTE]
> Already enabled on your device? Then there's nothing to do here — this is for new installs.

---

## ⚡ 2. JIT setup

🚀 Go to **Setup → JIT setup** and follow the on-screen steps. JIT is built into Amethyst — you don't need StikDebug or any other JIT app.

> [!IMPORTANT]
> If you run Amethyst inside **LiveContainer**, make sure the **Help process** option is turned **on** in LiveContainer before you start.

| Situation | WireGuard | No VPN | LocalDevVPN |
|:---:|:---:|:---:|:---:|
| Wi-Fi | ✅ | ✅ | ✅ |
| Cellular | ❌ | ✅ with Hotspot | ✅ with trick below |
| Offline | ❌ | ❌ | ✅ with trick below |

LocalDevVPN trick: turn VPN on with cellular, turn cellular off, launch, then turn cellular back on.

### 🚫🌐 No VPN (optional, one-time setup)

On **Wi-Fi** or **Personal Hotspot**, you can play without WireGuard or LocalDevVPN. Import a **classic pairing file** once:

1. 💻 Connect your iPhone to a computer with a cable and tap **Trust** on the iPhone.
2. 📄 Get the classic pairing file on the computer with [**iLoader**](https://github.com/nab138/iloader), then copy it to your iPhone.
3. 📥 In Amethyst, go to **Setup → JIT setup → No VPN** and tap **Import classic pairing file**.
4. ✅ Connect to Wi-Fi or turn on Personal Hotspot, then press **Play**. No VPN is needed.

> [!IMPORTANT]
> The classic pairing file must come from a computer. The **RemotePairing** file created on iOS 27 will not work for No VPN.
>
> Wi-Fi or Personal Hotspot alone will not work without the classic pairing file.

### 🌐 Loopback VPN (one-time setup)

If you don't import a classic pairing file, Amethyst needs a loopback VPN so it can talk to your own device. Set it up once:

1. 📥 In **Setup → JIT setup**, tap **Step 1** to download the official **WireGuard** app from the App Store. It's free.
2. 📄 Tap **Step 2** and share **Loopback.conf** to WireGuard. Tap **Allow** if iOS asks to add a VPN configuration.
3. 🔛 Open WireGuard, switch on the **Loopback** tunnel, then come back to Amethyst. The VPN status should show **connected**.
4. ✅ Finish the built-in StikJIT steps on the same screen, then press **Play**.

> [!NOTE]
> Already have **LocalDevVPN**? You can keep using it instead — just turn it on before preparing or launching the game. No WireGuard setup is needed.

> [!IMPORTANT]
> Keep the VPN on while preparing or launching the game. Use Wi-Fi when possible; WireGuard Loopback may not work on cellular data or in Airplane Mode.
