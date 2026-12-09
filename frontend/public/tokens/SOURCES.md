# Token and network artwork

These four PNGs were downloaded on 2026-12-03 from CoinGecko's image CDN, as listed by the
public CoinGecko API (`GET https://api.coingecko.com/api/v3/coins/{id}`, field `image.large`).
They are served locally by this application as static files (copied into the frontend image
from `public/`); browsers do not contact CoinGecko. By the owner's direction of 2026-12-09 the
interface shows no CoinGecko attribution.

| File | CoinGecko id | Source |
|---|---|---|
| `usdc.png` | `usd-coin` | https://coin-images.coingecko.com/coins/images/6319/large/USDC.png?1769615602 |
| `usdt.png` | `tether` | https://coin-images.coingecko.com/coins/images/325/large/Tether.png?1696501661 |
| `sol.png` | `solana` | https://coin-images.coingecko.com/coins/images/4128/large/solana.png?1718769756 |
| `pol.png` | `polygon-ecosystem-token` | https://coin-images.coingecko.com/coins/images/32440/large/pol.png?1759114181 |

The logos are trademarks of their issuers (Circle, Tether, the Solana Foundation and Polygon
Labs). Restoring the files follows the product owner's direction to use real CoinGecko icons; it
does not establish redistribution permission. The applicable CoinGecko plan, its attribution
requirement (now omitted from the interface), caching/refresh conditions and issuer-mark
permissions remain unverified. Confirm them with Legal before
production distribution; see [BLOCKERS.md](../../../docs/engineering/BLOCKERS.md).
