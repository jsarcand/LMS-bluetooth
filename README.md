# LMS-Bluetooth

Bluetooth gateway for [Lyrion Music Server](https://lyrion.org/). The computer that runs Lyrion pairs the devices. Headphones and Bluetooth speakers become their own players. A source, a remote, or a subwoofer stays linked to a player you choose. Nothing starts playing on its own.

A Pi’s built-in radio holds about eight devices. A USB dongle raises that number. You can run a gateway on more than one computer. Keep at most two Bluetooth audio streams playing at once.

Version 0.2.1. Lyrion 8.0 or newer.

[Lire en français](#français)

## Install from Lyrion

The computer still needs BlueZ, BlueALSA, and Python, as in the guide for your system below. Then, in Lyrion:

1. Settings → Plugins → additional repositories. Add:

   https://raw.githubusercontent.com/jsarcand/LMS-bluetooth/main/repo.xml

2. Install **Bluetooth** and restart Lyrion once.

Settings → Bluetooth is the registry. On a player, Extras → Bluetooth lists the inputs linked to that player.

## piCorePlayer

Lyrion is already running, and Bluetooth is on in the piCorePlayer web page.

1. From the piCorePlayer extensions page, install these if they are not already loaded: `python3.11`, `python3.11-bleak`, `dbus-python3.11`, `pcp-bt`, `bluez-alsa`. `slimserver.tcz` is already there when Lyrion runs.

2. On the Pi, as `tc`:

```sh
cd /tmp
wget -O lms-bluetooth.tcz https://raw.githubusercontent.com/jsarcand/LMS-bluetooth/main/pcp/lms-bluetooth.tcz
wget -O lms-bluetooth.tcz.md5.txt https://raw.githubusercontent.com/jsarcand/LMS-bluetooth/main/pcp/lms-bluetooth.tcz.md5.txt
wget -O lms-bluetooth.tcz.dep https://raw.githubusercontent.com/jsarcand/LMS-bluetooth/main/pcp/lms-bluetooth.tcz.dep
sudo cp lms-bluetooth.tcz lms-bluetooth.tcz.md5.txt lms-bluetooth.tcz.dep /etc/sysconfig/tcedir/optional/
grep -qx lms-bluetooth.tcz /etc/sysconfig/tcedir/onboot.lst || echo lms-bluetooth.tcz | sudo tee -a /etc/sysconfig/tcedir/onboot.lst
tce-load -i lms-bluetooth
```

If `tce-load` names a missing extension, install that extension from the piCorePlayer page and run `tce-load -i lms-bluetooth` again.

The extension copies the plugin into both Lyrion cache trees. It does not restart Lyrion and it does not start playback.

3. Headset buttons need the D-Bus policy. This reload does not restart BlueZ. A BlueZ restart drops BlueALSA.

```sh
sudo cp /usr/local/share/lms-bluetooth/Bluetooth/dbus/lyrion-bluetooth.conf /usr/local/etc/dbus-1/system.d/
dbus-send --system --type=method_call --dest=org.freedesktop.DBus / org.freedesktop.DBus.ReloadConfig
```

The policy is for user `tc`, which is the piCorePlayer account.

4. A BLE remote or a MartinLogan / Paradigm sub needs the HID-over-GATT plugin. If `/usr/local/etc/init.d/bluez` starts `bluetoothd` with `--noplugin=hog`, remove that option. Experimental mode has to be on: `--experimental` on that same line, or `Experimental = true` in `/usr/local/etc/bluetooth/main.conf`. Restarting Bluetooth disconnects devices. Start BlueALSA again afterwards:

```sh
sudo /usr/local/etc/init.d/bluez restart
sudo /usr/local/etc/init.d/bluealsa start
```

5. Restart Lyrion once from the piCorePlayer LMS page.

6. piCorePlayer keeps pairings in RAM. Save the card after this install, and again after you pair a device:

```sh
sudo filetool.sh -b
```

The same backup is the Backup button on the piCorePlayer main page.

A set-top that only lists speakers (a Fire TV, for example) will not show the Pi until the adapter looks like a speaker. In `/usr/local/etc/bluetooth/main.conf` set `Class = 0x000414`, make the adapter discoverable, pair, then turn discoverable off. Save with `filetool.sh -b`.

## Debian

These steps match the paths the plugin actually opens. The Lyrion user below is the account that runs the server. On the Debian package that is usually `squeezeboxserver`.

1. Install the audio stack. `bluez-alsa-utils` is BlueALSA. The Debian build has SBC and LDAC. AAC is not in that package.

```sh
sudo apt install bluez bluez-alsa-utils python3 python3-bleak python3-dbus squeezelite alsa-utils
```

If `python3` is older than 3.11, install the `python3.11` package and use that binary in the link below.

2. The helpers look up fixed paths. `PREFS` is the prefs directory Lyrion already uses. On the Debian package it is `/var/lib/squeezeboxserver/prefs`.

```sh
sudo mkdir -p /usr/local/bin
sudo ln -sf "$(command -v python3)" /usr/local/bin/python3.11
sudo ln -sf "$(command -v squeezelite)" /usr/local/bin/squeezelite
sudo mkdir -p /usr/local/slimserver
sudo ln -sfn "$PREFS" /usr/local/slimserver/prefs
```

`/usr/local/bin` has to stay on the default `PATH`, because one helper is started as `python3.11`.

3. Add the repository in Settings → Plugins, install **Bluetooth**, and restart Lyrion once. That writes the plugin into the directory this Lyrion package uses.

4. Put the Lyrion user in the `bluetooth` and `audio` groups, then restart Lyrion so the new groups apply:

```sh
sudo usermod -aG bluetooth,audio squeezeboxserver
```

5. The D-Bus policy shipped in the plugin names user `tc`. On Debian, copy `Bluetooth/dbus/lyrion-bluetooth.conf` from the installed plugin, change `tc` to the Lyrion user, and install it where Debian reads system policy:

```sh
sudo cp lyrion-bluetooth.conf /etc/dbus-1/system.d/lyrion-bluetooth.conf
sudo systemctl reload dbus
```

`reload` does not drop Bluetooth devices.

6. Start BlueALSA, and leave it enabled:

```sh
sudo systemctl enable --now bluez-alsa
```

If that unit name is different on your release, `systemctl list-units '*alsa*'` shows the one the package installed.

7. BLE remotes and MartinLogan / Paradigm subs need experimental BlueZ, with the HID-over-GATT plugin left on. In `/etc/bluetooth/main.conf`, under `[General]`:

```
Experimental = true
```

Do not set `Experimental = false`, and do not start `bluetoothd` with `--noplugin=hog`. Then:

```sh
sudo systemctl restart bluetooth
sudo systemctl restart bluez-alsa
```

Pairings are stored in `/var/lib/bluetooth` and stay across reboots. There is no `filetool.sh` step on Debian.

A set-top that only lists speakers needs the adapter to look like one. In `/etc/bluetooth/main.conf` set `Class = 0x000414`, make the adapter discoverable, pair, then turn discoverable off.

## After installation

Associate a device in Settings → Bluetooth. A headphone or a speaker becomes a player while it is connected. Powering that player on connects it. An input, a remote, or a subwoofer stays on the player you pick. Choose an input under Extras → Bluetooth when you want it to play. Play and pause on a headphone or a speaker control that player. The delay next to an input is how far that player sits from the picture.

Source: <https://github.com/jsarcand/LMS-bluetooth>

## Français

Passerelle Bluetooth pour Lyrion. L’ordinateur qui fait tourner Lyrion appaire les appareils. Un casque ou une enceinte Bluetooth devient sa propre platine. Une source, une télécommande ou un caisson reste lié à la platine que vous choisissez. Rien ne se met à jouer tout seul.

La radio intégrée d’un Pi tient environ huit appareils. Un dongle USB augmente ce nombre. La passerelle peut tourner sur plusieurs ordinateurs. Ne laissez pas plus de deux flux audio Bluetooth jouer en même temps.

Version 0.2.1. Lyrion 8.0 ou plus récent.

### Installer depuis Lyrion

L’ordinateur doit déjà avoir BlueZ, BlueALSA et Python, comme dans le guide de votre système plus bas. Ensuite, dans Lyrion :

1. Réglages → Greffons → dépôts supplémentaires. Ajoutez :

   https://raw.githubusercontent.com/jsarcand/LMS-bluetooth/main/repo.xml

2. Installez **Bluetooth** et relancez Lyrion une fois.

Réglages → Bluetooth est le registre. Sur une platine, Extras → Bluetooth liste les entrées liées à cette platine.

### piCorePlayer

Lyrion tourne déjà, et le Bluetooth est activé dans la page web de piCorePlayer.

1. Dans la page des extensions piCorePlayer, installez celles qui manquent : `python3.11`, `python3.11-bleak`, `dbus-python3.11`, `pcp-bt`, `bluez-alsa`. `slimserver.tcz` est déjà là si Lyrion tourne.

2. Sur le Pi, en tant que `tc` :

```sh
cd /tmp
wget -O lms-bluetooth.tcz https://raw.githubusercontent.com/jsarcand/LMS-bluetooth/main/pcp/lms-bluetooth.tcz
wget -O lms-bluetooth.tcz.md5.txt https://raw.githubusercontent.com/jsarcand/LMS-bluetooth/main/pcp/lms-bluetooth.tcz.md5.txt
wget -O lms-bluetooth.tcz.dep https://raw.githubusercontent.com/jsarcand/LMS-bluetooth/main/pcp/lms-bluetooth.tcz.dep
sudo cp lms-bluetooth.tcz lms-bluetooth.tcz.md5.txt lms-bluetooth.tcz.dep /etc/sysconfig/tcedir/optional/
grep -qx lms-bluetooth.tcz /etc/sysconfig/tcedir/onboot.lst || echo lms-bluetooth.tcz | sudo tee -a /etc/sysconfig/tcedir/onboot.lst
tce-load -i lms-bluetooth
```

Si `tce-load` nomme une extension manquante, installez-la depuis la page piCorePlayer, puis relancez `tce-load -i lms-bluetooth`.

L’extension copie le plugin dans les deux arbres de cache de Lyrion. Elle ne relance pas Lyrion et ne démarre aucune lecture.

3. Les touches du casque ont besoin de la politique D-Bus. Ce rechargement ne redémarre pas BlueZ. Un redémarrage de BlueZ coupe BlueALSA.

```sh
sudo cp /usr/local/share/lms-bluetooth/Bluetooth/dbus/lyrion-bluetooth.conf /usr/local/etc/dbus-1/system.d/
dbus-send --system --type=method_call --dest=org.freedesktop.DBus / org.freedesktop.DBus.ReloadConfig
```

La politique vise l’utilisateur `tc`, le compte piCorePlayer.

4. Une télécommande BLE ou un caisson MartinLogan / Paradigm a besoin du greffon HID-over-GATT. Si `/usr/local/etc/init.d/bluez` lance `bluetoothd` avec `--noplugin=hog`, retirez cette option. Le mode expérimental doit être actif : `--experimental` sur la même ligne, ou `Experimental = true` dans `/usr/local/etc/bluetooth/main.conf`. Redémarrer le Bluetooth déconnecte les appareils. Relancez BlueALSA ensuite :

```sh
sudo /usr/local/etc/init.d/bluez restart
sudo /usr/local/etc/init.d/bluealsa start
```

5. Relancez Lyrion une fois depuis la page LMS de piCorePlayer.

6. piCorePlayer garde les appairages en mémoire vive. Enregistrez la carte après cette installation, et encore après chaque appairage :

```sh
sudo filetool.sh -b
```

Le bouton Backup de la page principale piCorePlayer fait la même chose.

Un boîtier qui ne liste que des enceintes (un Fire TV, par exemple) ne montre le Pi que si l’adaptateur ressemble à une enceinte. Dans `/usr/local/etc/bluetooth/main.conf`, mettez `Class = 0x000414`, rendez l’adaptateur visible, appairez, puis retirez le mode visible. Enregistrez avec `filetool.sh -b`.

### Debian

Ces étapes correspondent aux chemins que le plugin ouvre vraiment. L’utilisateur Lyrion est le compte qui fait tourner le serveur. Avec le paquet Debian, c’est en général `squeezeboxserver`.

1. Installez la pile audio. `bluez-alsa-utils` fournit BlueALSA. La version Debian a SBC et LDAC. L’AAC n’est pas dans ce paquet.

```sh
sudo apt install bluez bluez-alsa-utils python3 python3-bleak python3-dbus squeezelite alsa-utils
```

Si `python3` est plus ancien que 3.11, installez le paquet `python3.11` et utilisez ce binaire dans le lien plus bas.

2. Les assistants cherchent des chemins fixes. `PREFS` est le dossier de préférences que Lyrion utilise déjà. Avec le paquet Debian, c’est `/var/lib/squeezeboxserver/prefs`.

```sh
sudo mkdir -p /usr/local/bin
sudo ln -sf "$(command -v python3)" /usr/local/bin/python3.11
sudo ln -sf "$(command -v squeezelite)" /usr/local/bin/squeezelite
sudo mkdir -p /usr/local/slimserver
sudo ln -sfn "$PREFS" /usr/local/slimserver/prefs
```

`/usr/local/bin` doit rester dans le `PATH` par défaut, parce qu’un assistant est lancé sous le nom `python3.11`.

3. Ajoutez le dépôt dans Réglages → Greffons, installez **Bluetooth**, et relancez Lyrion une fois. Le plugin se place dans le dossier que ce paquet Lyrion utilise.

4. Mettez l’utilisateur Lyrion dans les groupes `bluetooth` et `audio`, puis relancez Lyrion pour qu’il prenne les groupes :

```sh
sudo usermod -aG bluetooth,audio squeezeboxserver
```

5. La politique D-Bus livrée avec le plugin nomme l’utilisateur `tc`. Sous Debian, copiez `Bluetooth/dbus/lyrion-bluetooth.conf` depuis le plugin installé, remplacez `tc` par l’utilisateur Lyrion, et placez le fichier là où Debian lit les politiques système :

```sh
sudo cp lyrion-bluetooth.conf /etc/dbus-1/system.d/lyrion-bluetooth.conf
sudo systemctl reload dbus
```

`reload` ne coupe pas les appareils Bluetooth.

6. Démarrez BlueALSA et laissez-le actif :

```sh
sudo systemctl enable --now bluez-alsa
```

Si le nom de l’unité diffère sur votre version, `systemctl list-units '*alsa*'` montre celle que le paquet a installée.

7. Les télécommandes BLE et les caissons MartinLogan / Paradigm ont besoin du mode expérimental de BlueZ, avec le greffon HID-over-GATT laissé actif. Dans `/etc/bluetooth/main.conf`, sous `[General]` :

```
Experimental = true
```

Ne mettez pas `Experimental = false`, et ne lancez pas `bluetoothd` avec `--noplugin=hog`. Ensuite :

```sh
sudo systemctl restart bluetooth
sudo systemctl restart bluez-alsa
```

Les appairages restent dans `/var/lib/bluetooth` après un redémarrage. Il n’y a pas d’étape `filetool.sh` sous Debian.

Un boîtier qui ne liste que des enceintes a besoin que l’adaptateur y ressemble. Dans `/etc/bluetooth/main.conf`, mettez `Class = 0x000414`, rendez l’adaptateur visible, appairez, puis retirez le mode visible.

### Ensuite

Associez un appareil dans Réglages → Bluetooth. Un casque ou une enceinte devient une platine tant qu’il est connecté. Allumer cette platine le connecte. Une entrée, une télécommande ou un caisson reste sur la platine choisie. Choisissez une entrée sous Extras → Bluetooth quand vous voulez l’entendre. Lecture et pause sur un casque ou une enceinte commandent cette platine. Le décalage à côté d’une entrée règle l’écart entre cette platine et l’image.

Sources : <https://github.com/jsarcand/LMS-bluetooth>
