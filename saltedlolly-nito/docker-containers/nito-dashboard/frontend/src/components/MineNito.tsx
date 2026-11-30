const SITE = "https://mining.nito.tools";

// Invites people to mine Nito at Nito Tools Mining (run by the author of this
// app). Fixed text: nothing is fetched from the pool, so the dashboard still
// only talks to your own node. Mainnet only, as that's what the pool mines.
export function MineNito({ network }: { network: string | null }) {
  if (network !== "mainnet") return null;
  return (
    <section className="panel mine" aria-labelledby="mine-title">
      <div className="mine-intro">
        <span className="mine-chip">Mining</span>
        <h2 id="mine-title" className="mine-title">
          Mine Nito with Nito Tools
        </h2>
        <p className="mine-text">
          Mine Nito today with any Bitcoin (SHA-256) miner. Point it at{" "}
          <a href={SITE} target="_blank" rel="noopener noreferrer">
            mining.nito.tools
          </a>{" "}
          and help secure the network you're running a node for. Mine in the pool and get paid for every block it
          finds, or go solo and keep the whole block reward when you find one.
        </p>
        <ul className="mine-points">
          <li>1% fee, pool and solo</li>
          <li>No account or sign-up: you're paid to your Nito address</li>
          <li>Pool payouts every hour</li>
          <li>
            Keep an eye on your miners' hashrate, shares and earnings on the{" "}
            <a href={`${SITE}/#pool/mining`} target="_blank" rel="noopener noreferrer">
              mining dashboard
            </a>
          </li>
        </ul>
        <a className="mine-cta" href={SITE} target="_blank" rel="noopener noreferrer">
          Start mining at mining.nito.tools
          <span aria-hidden="true"> →</span>
        </a>
        <p className="mine-new">
          New to mining?{" "}
          <a href={`${SITE}/#pool/start`} target="_blank" rel="noopener noreferrer">
            Start here
          </a>
          : which miner to get, and how to set it up.
        </p>
      </div>

      <dl className="mine-connect">
        <div>
          <dt>Pool</dt>
          <dd>
            <code>stratum+tcp://pool.nito.tools:2222</code>
          </dd>
        </div>
        <div>
          <dt>Solo</dt>
          <dd>
            <code>stratum+tcp://solo.nito.tools:3333</code>
          </dd>
        </div>
        <div>
          <dt>Username</dt>
          <dd>
            Your Nito address and a worker name, e.g. <code>nito1q….rig1</code>
          </dd>
        </div>
        <div>
          <dt>Password</dt>
          <dd>
            <code>x</code>
          </dd>
        </div>
        <p className="mine-note">
          Use an address starting <code>nito1q</code> or <code>nito1p</code>. Private <code>nito1x</code> addresses
          can't receive mining rewards. Rented hashrate and large farms: see the site for port 8888.
        </p>
      </dl>
    </section>
  );
}
