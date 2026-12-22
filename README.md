# LMS-Bluetooth

This is both a lyrion plugin and a PiCorePlayer bridge that allows management, connection and allocation of bluetooth devices discovered by the PcP computer.  It allows the virtual attribution of a bluetooth remote control to an audio endpoint, the automatic configuration of a bluetooth speaker as a Lyrion endpoint, the control of BluetoothLE subwoofers (Martin Logan / Paradigm / SVS (untested)) and low latency bluetooth audio transfer to any LMS endpoint resulting in synced A/V.  
The bridge is controllable from
within the Lyrion interface.
Many such bridges can be run on the network and the Lyrion plugin will auto-detect these.

A Raspberry Pi holds eight Bluetooth devices on its built-in radio. An extra dongle raises that number. The bridge can be installed on several computers. Turn on at most two audio streams at a time.

Version 0.2.1.

[Lire en français](#français)

## Lyrion repository

In Settings → Plugins → additional repositories, add:

https://raw.githubusercontent.com/jsarcand/LMS-bluetooth/main/repo.xml

Lyrion downloads `Bluetooth-0.2.1.zip` and checks its SHA1. The archive contains a `Bluetooth/` folder with `install.xml` at the plugin root.

The player menu can read the page with `bluetooth page noscan:1`. That returns the known cards and does not scan. The Bluetooth menu itself still scans. Identity lookups and subwoofer reads run in another process, so they do not freeze Lyrion.

Extras → Bluetooth, on a player, lists the inputs linked to that player. Choosing one starts it. The same menu groups that player's drift and subwoofer settings. The plugin settings page in Lyrion edits the same registry: devices, links, drift, output players, subwoofer settings, inputs, and bridges. Standard Material Skin shows that page in its settings frame.

## Headphones, speakers, and re-pairing

A local headphone or speaker, one that has no bridge, becomes its own Lyrion player. The player is present while the link is up. Headphones follow the connection. A speaker set to stay available keeps its player. Powering that player on connects the speaker, and powering it off disconnects it. Removing that device in the plugin runs `bluetoothctl remove`, so BlueZ drops the bond, and the paired list is refreshed. For three minutes the plugin does not adopt that address back from a stale paired list. Adding the device asks BlueZ first. When BlueZ already reports `Paired: yes`, the bond is left as it is. Otherwise the plugin scans, pairs, trusts, and connects, and it does not remove a bond on that path. A subwoofer, a remote, an input, or a device that belongs to a bridge is dropped from the Lyrion registry only.

When that local output is its own player and a connection fails, the plugin can pair it again. It does this when the link key is missing (`br-connection-key-missing`), when authentication fails (`AuthenticationFailed`, `AuthenticationRejected`, or `AuthenticationCanceled`), or when a fresh `bluetoothctl info` says `Paired: no` or that the device is not available. A connect log that only says the device is unpaired or not available is ignored. A device that is paired and merely disconnected is left alone, so headphones that are off or out of range stay paired.

The plugin tries twice. After the second try it waits 10 minutes, then the count starts again. A link that is paired and connected clears the count at once. A repair already in progress is left to finish, and a stale lock is dropped after 3 minutes. No repair starts while a Bluetooth input is playing, or during the 3 minutes after the device was removed. The info snapshot has to be from the last 45 seconds. A leftover connect log older than a day is ignored.

That repair removes the device, scans for classic Bluetooth, pairs, trusts, and connects. Headphones have to be in pairing mode before a new link key can be made. Power on alone is not enough. When BlueZ then reports `Paired: yes`, the plugin runs `sudo -n filetool.sh -b`, with a 60 second limit when `timeout` is installed, so piCorePlayer keeps the new link key. If that backup fails, the log says to run `sudo filetool.sh -b` by hand. An add that finds the device already paired does not run this backup.

## Remote profiles

A handheld remote is labeled when it is adopted from a scan or from the paired list. The label is stored as the device profile. `g20s` is a name that contains G20S, with or without the word remote. `xiaomi` is a remote whose name also contains Xiaomi or Mi Box. `firetv` is a remote whose name also contains Fire TV, FireTV, or Amazon. Any other remote gets an empty profile. The Fire TV stick has no "remote" in its name, so it stays an input. These three profiles are names only. This plugin does not map them to buttons.

## Voice audio

The settings page can send a voice remote's microphone to Lyrion Intelligence. It is off by default, so it does not read the remote while another program already does. Turning it on starts `Bluetooth/bt-voice.py`. Turning it off stops that process from its pid file. The microphone button is HID report 1, usage `0x221`. While it is held, report 3 is IMA-ADPCM and is decoded to 16 kHz mono 16-bit PCM. Each phrase is posted to the Intelligence ingest (by default `http://127.0.0.1:9000/plugins/Intelligence/ingest`) with `destination=intelligence`, the linked player's id, and the ingest token. The token is kept in the plugin preferences and in a private file. The page never shows it again. The address has to be `http` or `https`.

## Playback buttons

`Bluetooth/bt-keys.py` registers one AVRCP player for each open headphone or speaker endpoint. BlueZ 5.84 is given an MPRIS player on the bus name `org.lyrion.Bluetooth`, with control allowed, which is what makes the headset buttons arrive. Play, pause, play/pause, stop, next, and previous become Lyrion CLI commands for that player only. The call returns before Lyrion answers. Pause sends `pause 1`. Previous restarts the track when more than 3 seconds have elapsed, and otherwise goes to the previous track. The process sends a command only when a button is pressed. The plugin starts and stops it.

`Bluetooth/dbus/lyrion-bluetooth.conf` lets user `tc` own `org.lyrion.Bluetooth`, and lets root, which is how `bluetoothd` runs, call that name. On piCorePlayer, copy the file to `/usr/local/etc/dbus-1/system.d/lyrion-bluetooth.conf` and reload the system bus. The extension copies the file into the plugin directory only.

`Bluetooth/bt-meta.py` runs the other way. It polls BlueZ and writes the track title, artist, album, duration, and position where Lyrion can read them. The time shown on the player follows that position. The audio stream is not seeked. It also mirrors BlueALSA volume and the Lyrion volume, 0–127 against 0–100, and ignores a change smaller than 2. Soft volume stays off, so the two controls are not stacked. The plugin starts this watcher as well.

## Subwoofer reads

MartinLogan and Paradigm share the ASCII frames. The level on the wire is an integer from 0 to 100. `VOL38;` is level 38. The printed −40 to +12 dB label is a different scale. A settings read skips the GAP name and the manufacturer. It waits 0.15 s after subscribe, asks for the level first, and writes a partial result after each answer so the panel can show it before the other four arrive. The read is complete only when mode, level, phase, polarity, and low-pass are all present. A helper still running from an older copy of the script is stopped, with SIGKILL if it ignores SIGTERM, and that sub's link is dropped so the new process can connect. SVS stays a separate frame and is not sent.

## piCorePlayer

The extension is `pcp/lms-bluetooth.tcz` (gzip, 16K blocks, the same as the other extensions on piCorePlayer 11). Copy these three files into the tce optional directory (`/etc/sysconfig/tcedir/optional`):

- `lms-bluetooth.tcz`
- `lms-bluetooth.tcz.md5.txt`
- `lms-bluetooth.tcz.dep`

Add `lms-bluetooth.tcz` to `onboot.lst` if it should load at every boot. Load it with `tce-load -i lms-bluetooth`, or reboot. The extension copies the plugin into both Lyrion cache trees. It does not restart Lyrion and it does not start playback. Restart Lyrion once so the new files are loaded.

`lms-bluetooth.tcz.dep` asks for `slimserver.tcz`, `python3.11.tcz`, `python3.11-bleak.tcz`, `dbus-python3.11.tcz`, `pcp-bt.tcz`, and `bluez-alsa.tcz`.

## Français

Plugin Lyrion. Il tient le registre des dispositifs Bluetooth, de leur platine et du drift. Le bridge est prévenu ensuite. Rien ne se met à jouer.

Un Raspberry Pi garde huit appareils Bluetooth sur sa radio intégrée. Un dongle supplémentaire augmente ce nombre. La passerelle peut être installée sur plusieurs ordinateurs. N’activez que deux flux à la fois.

Version 0.2.1.

### Dépôt Lyrion

Dans Réglages → Greffons → dépôts supplémentaires :

https://raw.githubusercontent.com/jsarcand/LMS-bluetooth/main/repo.xml

Lyrion télécharge `Bluetooth-0.2.1.zip` et vérifie son SHA1. L’archive contient un dossier `Bluetooth/` avec `install.xml` à la racine du plugin.

Le menu de la platine peut lire la page avec `bluetooth page noscan:1`. Cela renvoie les cartes déjà connues, sans balayage. Le menu Bluetooth lui-même balaie encore. Les lectures d’identité et du caisson tournent dans un autre processus, donc elles ne figent pas Lyrion.

Extras → Bluetooth, sur une platine, liste les entrées liées à cette platine. L’appui en démarre une. Le même menu regroupe le drift et les réglages du caisson de cette platine. La page de réglages du plugin dans Lyrion édite le même registre : dispositifs, liens, drift, platines de sortie, réglages du caisson, entrées et bridges. Le Material Skin standard affiche cette page dans son cadre de réglages.

### Écouteurs, haut-parleurs et nouvel appairage

Un casque ou une enceinte sans bridge, sur l’adaptateur local, devient sa propre platine Lyrion. La platine est là tant que le lien est ouvert. Les écouteurs suivent la connexion. Une enceinte réglée pour rester disponible garde sa platine. Allumer cette platine connecte l’enceinte, et l’éteindre la déconnecte. Retirer cet appareil dans le plugin lance `bluetoothctl remove` : BlueZ oublie l’appairage, et la liste des appareils appairés est relue. Pendant trois minutes, le plugin ne reprend pas cette adresse depuis une liste périmée. L’ajout interroge BlueZ d’abord. Si BlueZ répond déjà `Paired: yes`, le lien reste tel quel. Sinon le plugin balaie, appaire, fait confiance et connecte, sans retirer un lien sur ce chemin. Un caisson, une télécommande, une entrée, ou un appareil qui appartient à un bridge, est seulement retiré du registre Lyrion.

Quand cette sortie locale est sa propre platine et qu’une connexion échoue, le plugin peut l’appairer de nouveau. Il le fait si la clé de lien manque (`br-connection-key-missing`), si l’authentification échoue (`AuthenticationFailed`, `AuthenticationRejected` ou `AuthenticationCanceled`), ou si un `bluetoothctl info` récent dit `Paired: no` ou que l’appareil n’est pas disponible. Un journal de connexion qui dit seulement que l’appareil n’est pas appairé, ou qu’il n’est pas disponible, est ignoré. Un appareil appairé et simplement déconnecté est laissé tranquille : des écouteurs éteints ou hors de portée restent appairés.

Le plugin essaie deux fois. Après le second essai, il attend 10 minutes, puis le compte repart. Un lien appairé et connecté remet le compte à zéro tout de suite. Un essai déjà en cours va au bout, et un verrou périmé est levé après 3 minutes. Aucun essai ne démarre pendant qu’une entrée Bluetooth joue, ni pendant les 3 minutes qui suivent un retrait. L’instantané `info` doit dater des 45 dernières secondes. Un journal de connexion de plus d’un jour est ignoré.

Cet essai retire l’appareil, balaie le Bluetooth classique, appaire, fait confiance et connecte. Les écouteurs doivent être en mode appairage pour une nouvelle clé. Les allumer ne suffit pas. Quand BlueZ répond ensuite `Paired: yes`, le plugin lance `sudo -n filetool.sh -b`, limité à 60 secondes si `timeout` est installé, pour garder la clé sur la carte piCorePlayer. Si cette sauvegarde échoue, le journal demande de lancer `sudo filetool.sh -b` à la main. Un ajout qui trouve l’appareil déjà appairé ne lance pas cette sauvegarde.

### Profils de télécommandes

Une télécommande est étiquetée quand elle est adoptée depuis un balayage ou depuis la liste appairée. L’étiquette est enregistrée comme profil de l’appareil. `g20s` est un nom qui contient G20S, avec ou sans le mot remote. `xiaomi` est une télécommande dont le nom contient aussi Xiaomi ou Mi Box. `firetv` est une télécommande dont le nom contient aussi Fire TV, FireTV ou Amazon. Toute autre télécommande a un profil vide. Le Fire TV stick n’a pas « remote » dans son nom, donc il reste une entrée. Ces trois profils sont des noms. Ce plugin ne les traduit pas en touches.

### Audio vocal

La page de réglages peut envoyer le microphone d’une télécommande vocale à Lyrion Intelligence. C’est éteint par défaut, donc la télécommande n’est pas lue tant qu’un autre programme la lit déjà. L’activer lance `Bluetooth/bt-voice.py`. Le désactiver arrête ce processus à partir de son fichier pid. Le bouton du microphone est le rapport HID 1, usage `0x221`. Pendant qu’il est tenu, le rapport 3 est de l’IMA-ADPCM, décodé en PCM 16 kHz mono 16 bits. Chaque phrase est envoyée à l’ingest Intelligence (par défaut `http://127.0.0.1:9000/plugins/Intelligence/ingest`) avec `destination=intelligence`, l’identifiant de la platine liée et le jeton d’ingest. Le jeton reste dans les préférences du plugin et dans un fichier privé. La page ne le réaffiche pas. L’adresse doit être `http` ou `https`.

### Touches de lecture

`Bluetooth/bt-keys.py` enregistre un lecteur AVRCP pour chaque sortie casque ou enceinte ouverte. BlueZ 5.84 reçoit un lecteur MPRIS sur le nom de bus `org.lyrion.Bluetooth`, avec le contrôle autorisé, ce qui fait arriver les touches du casque. Lecture, pause, lecture/pause, arrêt, suivant et précédent deviennent des commandes CLI Lyrion pour cette platine seulement. L’appel revient avant la réponse de Lyrion. Pause envoie `pause 1`. Précédent reprend la piste au début après 3 secondes, sinon il passe à la piste précédente. Le processus n’envoie une commande que lorsqu’une touche est pressée. Le plugin le démarre et l’arrête.

`Bluetooth/dbus/lyrion-bluetooth.conf` permet à l’utilisateur `tc` de posséder `org.lyrion.Bluetooth`, et à root, sous lequel tourne `bluetoothd`, d’appeler ce nom. Sur piCorePlayer, copier le fichier vers `/usr/local/etc/dbus-1/system.d/lyrion-bluetooth.conf` et recharger le bus système. L’extension copie le fichier seulement dans le dossier du plugin.

`Bluetooth/bt-meta.py` va dans l’autre sens. Il interroge BlueZ et écrit le titre, l’artiste, l’album, la durée et la position là où Lyrion peut les lire. Le temps affiché suit cette position. Le flux audio n’est pas déplacé. Il aligne aussi le volume BlueALSA et le volume Lyrion, 0–127 face à 0–100, et ignore un écart de moins de 2. Le volume logiciel reste éteint, donc les deux réglages ne s’additionnent pas. Le plugin démarre aussi cet assistant.

### Lectures du caisson

MartinLogan et Paradigm partagent les trames ASCII. Le niveau sur le fil est un entier de 0 à 100. `VOL38;` est le niveau 38. L’étiquette imprimée −40 à +12 dB est une autre échelle. Une lecture des réglages saute le nom GAP et le fabricant. Elle attend 0,15 s après l’abonnement, demande le niveau en premier, et écrit un résultat partiel après chaque réponse pour que le panneau puisse l’afficher avant les quatre autres. La lecture est complète seulement quand le mode, le niveau, la phase, la polarité et le passe-bas sont tous là. Un assistant encore lancé depuis une copie plus ancienne du script est arrêté, avec SIGKILL s’il ignore SIGTERM, et le lien de ce caisson est coupé pour que le nouveau processus puisse se connecter. SVS reste une trame à part et n’est pas envoyé.

### piCorePlayer

L’extension est `pcp/lms-bluetooth.tcz` (gzip, blocs de 16K, comme les autres extensions de piCorePlayer 11). Copier ces trois fichiers dans le dossier optional de tce (`/etc/sysconfig/tcedir/optional`) :

- `lms-bluetooth.tcz`
- `lms-bluetooth.tcz.md5.txt`
- `lms-bluetooth.tcz.dep`

Ajouter `lms-bluetooth.tcz` à `onboot.lst` si l’extension doit se charger à chaque démarrage. La charger avec `tce-load -i lms-bluetooth`, ou redémarrer. L’extension copie le plugin dans les deux arbres de cache de Lyrion. Elle ne relance pas Lyrion et ne démarre aucune lecture. Relancer Lyrion une fois pour prendre les nouveaux fichiers.

`lms-bluetooth.tcz.dep` demande `slimserver.tcz`, `python3.11.tcz`, `python3.11-bleak.tcz`, `dbus-python3.11.tcz`, `pcp-bt.tcz` et `bluez-alsa.tcz`.
