<h1><a href="https://saltedlolly.com">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../assets/saltedlolly/saltedlolly-wordmark-dark-bg.png">
  <img alt="saltedlolly" src="../assets/saltedlolly/saltedlolly-wordmark-light-bg.png" height="36" align="right">
</picture>
</a>
Nito for Umbrel</h1>

Run your own [Nito](https://nito.network/) node on your Umbrel, with a dashboard that shows what's happening on the network as it happens.

![The Nito dashboard on an Umbrel, showing the latest blocks and the node at a glance](gallery/1.jpg)

Nito is a SHA-256 proof-of-work blockchain built on Bitcoin Core, with one-minute blocks and coins issued over 200 years. It launched fairly in August 2024, with no premine. Running a node means your Umbrel keeps its own full copy of the blockchain, checks every block for itself, and passes blocks and transactions on to other nodes, which makes the network stronger.

The node has no wallet. It's for following and supporting the network, not for holding coins.

## Getting started

1. Add the saltedlolly Community App Store to your Umbrel ([how](https://github.com/saltedlolly/umbrel-app-store#-how-to-access-the-app-store-on-your-umbrel)).
2. Install **Nito**.
3. Open it. The node starts downloading and checking the blockchain from the beginning. The dashboard shows how far it has got and roughly how long is left. Depending on your Umbrel and your connection, this takes from a few minutes to an hour or so.
4. Optional, but it helps the network: [open port 8820](#help-the-network-open-port-8820) on your router.

The blockchain takes about 700 MB today and grows slowly.

## The dashboard

The dashboard opens without Umbrel's login, because it only shows information: it has no settings or controls, and it never shows your peers' addresses.

- **Latest blocks:** the newest blocks as a chain, with each new one sliding in when it's found, about once a minute, and a timer since the last one.
- **At a glance:** block height, how many nodes you're connected to (in and out), transactions waiting, chain size, uptime, node version and network.
- **Time between blocks:** how long each block took against the one-minute target, with a moving average line so you can see how closely the network sticks to it.
- **Transactions per block** and the **mempool** (transactions waiting to go into a block).
- **Connected peers:** a world map of the countries the nodes connected to yours are in, and which versions of Nito they run.
- **Network hashrate:** how much mining power the whole network has.
- **Who found the blocks:** which pools and miners found the last day's blocks.
- **Your node's traffic:** how fast your node is uploading and downloading, and the totals since it started.
- **Mine Nito:** how to start mining Nito at [Nito Tools Mining](https://mining.nito.tools), with the pool's connection details (mainnet only).
- **Time ranges:** most charts can show the last hour, 24 hours, 7 days or 30 days.
- Light and dark themes, with a picker at the top right.

![Charts of the time between blocks, transactions per block and the mempool, beside a world map of connected peers](gallery/2.jpg)

![The network hashrate, who found the blocks, your node's traffic and the versions of Nito your peers run](gallery/3.jpg)

## Help the network: open port 8820

Your node connects out to other nodes on its own, but other nodes can only connect **in** to it if port `8820` (TCP) is forwarded to your Umbrel on your router. Nodes that accept incoming connections make the Nito network stronger. The dashboard tells you if nobody has connected in after 30 minutes, and shows a tick once someone has.

1. Give your Umbrel a fixed local address on your router (often called a *DHCP reservation*), so the rule keeps pointing at it.
2. In your router's settings, find *Port forwarding* and forward TCP port `8820` to that address, port `8820`.

Every router is different: search for your router's model and "port forwarding" for exact steps. Only do this if you're comfortable with your Umbrel accepting connections from the internet on this port. Only the Nito node listens on it.

## Mine Nito

Running a node keeps a copy of the chain and passes blocks on. Mining is what finds new blocks and secures the network. Mine Nito today with any Bitcoin (SHA-256) miner: point it at [Nito Tools Mining](https://mining.nito.tools), a pool and solo mining service run by the author of this app.

- **Pool:** mine together and get paid for every block the pool finds, with payouts every hour. `stratum+tcp://pool.nito.tools:2222`
- **Solo:** keep the whole block reward when your miner finds a block. `stratum+tcp://solo.nito.tools:3333`
- **Username:** your Nito address (starting `nito1q` or `nito1p`), a dot and a worker name, e.g. `nito1q….rig1`. **Password:** `x`.
- 1% fee, and no account or sign-up: rewards are paid straight to your address.

New to mining? The [getting started guide](https://mining.nito.tools/#pool/start) explains which miner to get and how to set it up. Once you're mining, the [mining dashboard](https://mining.nito.tools/#pool/mining) shows your miners' hashrate, shares and earnings.

## Your data and backups

- The blockchain is stored in the app's own folder. It survives restarts and updates, and it's deleted if you uninstall the app.
- The blockchain is **not included in Umbrel backups**, because your node can download it again. After restoring a backup, the node simply catches up from the network.
- The node's small settings files and the dashboard's chart history are backed up. The node has no wallet, so there's nothing else to keep safe.

## Privacy

- **Peer countries** are looked up in a database built into the app ([DB-IP](https://db-ip.com)'s free country list), so peer addresses never leave your Umbrel.
- **Update notices:** the dashboard checks this app store on GitHub for a newer version of the app.
- Everything else on the dashboard comes straight from your own node.

Like any node, yours connects to other Nito nodes on the internet, so they can see your Umbrel's internet address.

## Updates

New versions arrive through Umbrel's normal app updates. The first three numbers of the version always match the Nito Core version the node runs. Later releases add a fourth number, for example v4.0.0.1, for dashboard improvements or a rebuilt node image.

## How the node is built

The node runs Nito Core's official release programs, packaged by [nito-docker](https://github.com/Nito-Tools/nito-docker), so your Umbrel runs exactly what other Nito nodes run. Before a new version is used, nito-docker checks that the download is signed with Nito Core's release key, matches its published checksums, and was built by Nito Core's own GitHub release workflow rather than uploaded by hand. nito-docker images are rebuilt each month when there are security updates, and each new build reaches this app automatically after two days.

## Credits

- **Nito**: [NitoNetwork/Nito-core](https://github.com/NitoNetwork/Nito-core)
- **Node image**: [Nito-Tools/nito-docker](https://github.com/Nito-Tools/nito-docker)
- **Packaging and dashboard**: Olly Stedall (saltedlolly)
- **Country lookups**: [IP Geolocation by DB-IP](https://db-ip.com) (CC BY 4.0)
- **World map**: [world-atlas](https://github.com/topojson/world-atlas) (Natural Earth, public domain)

## Support

For problems with this Umbrel app, open an issue at [saltedlolly/umbrel-app-store](https://github.com/saltedlolly/umbrel-app-store/issues).
