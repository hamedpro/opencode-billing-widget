# OpenCode Billing Widget

Today's **ArvanCloud AIaaS** spending and the money left, always in your macOS menu bar.

The menu bar shows two compact numbers:

```
224K · 400K
```

**Today's spend in Toman** · **wallet balance rounded down to 50K Toman**.

Click it for the full picture: today, this week, this month, the monthly budget, the exact wallet balance, and a per-model token breakdown (input, output, cache).

![Dropdown preview](docs/preview.png)

## What it reads

Spending is **Arvan's reported spend** for the AIaaS access user `opencode`, not a token × price guess:

| Number | Source |
| --- | --- |
| Month spend | `GET /ai/v1/domains/{domain}/access-management/users/{user}/usage` → `spendMicroIRR / 1e6` (IRR), for access user `opencode` only. The same call supplies the budget and request count. |
| Money left | `GET /resid/v1/wallets/me` → `totalBalance` (IRR), shown as Toman (`÷ 10`). The menu bar rounds it **down** to the nearest 50,000 Toman. |
| Today & this week | Shares of the month's reported spend, weighted by OpenCode's own token cost per model. Arvan's per-user usage endpoint only reports monthly spend and its metrics endpoint only retains ~24 hours, so day/week cannot be read directly. |
| Token breakdown | `~/.local/share/opencode/opencode.db`, table `session_message`, assistant messages (`tokens.input`, `output`, `cache.read`, `cache.write`, `model.id`). Opened read-only. |
| Model prices | `GET /ai/v1/models`, limited to the models the access user may call, cached for 6 hours in `~/Library/Application Support/OpenCodeBillingWidget/prices.json` and reused if the catalogue is unreachable. |

A few details that matter:

- **Timezone:** all period boundaries use `Asia/Tehran`. "This week" starts **Saturday** at 00:00. "This month" is the calendar month.
- **Why allocate instead of token × price:** Arvan's list prices and its actual reported charge differ (discounts, cache accounting, etc.), and the user explicitly wants reported spend. `month` is therefore exact as reported by Arvan, `today = month × todayCost / monthCost`, and `week` is the same for the part of the week inside the month plus, when the week began in the previous month, that month's reported spend × its carry-in share. The widget never invents money: shares are clamped to `0...monthSpend`.
- **Other providers are ignored:** OpenCode records whose model has no Arvan price for this access user (or belongs to another gateway) are excluded from both the breakdown and the spend weighting.
- **No OpenCode records:** if the local database has no usable token records for the month (for example OpenCode is not running on this Mac), month spend still shows correctly and today/week stay at 0.

## Setup

You need macOS 14+, Command Line Tools (Swift compiler), `curl`, and an ArvanCloud account with the AIaaS gateway and access user you want to watch.

### 1. Create a least-privilege machine user

In the Arvan panel: **Settings → IAM → Machine users → Create machine user**.

- Name: `opencode-meter` (display name and description are free-form).
- Roles: **AIaaS viewer** (`aiaas.viewer`) and **Billing reporter** (`billing.reporter`). These are the narrowest predefined roles that can read AIaaS usage and the wallet. Arvan has no separate read-only AIaaS role beyond `aiaas.viewer`; the machine user gets no write permissions.
- Create an API key for that machine user. It looks like `apikey <uuid>`.

The widget only calls read endpoints: `GET /resid/v1/wallets/me`, `GET /ai/v1/domains`, `GET /ai/v1/domains/{id}/access-management/users`, `…/users/{id}/usage`, and `GET /ai/v1/models`.

### 2. Configure

```bash
git clone https://github.com/hamedpro/opencode-billing-widget.git
cd opencode-billing-widget
cp .env.example .env
$EDITOR .env          # paste ARVAN_API_KEY, check the access user name
chmod 600 .env
```

`.env` keys:

| Key | Meaning | Default |
| --- | --- | --- |
| `ARVAN_API_KEY` | Machine-user key, `apikey <uuid>` (a bare UUID is also accepted) | required |
| `ARVAN_ACCESS_USER_NAME` | AIaaS access-management user to report on (the `opencode` key/user, not the gateway name) | `opencode` |
| `ARVAN_DOMAIN_NAME` | AIaaS domain (gateway) that owns the access user | `personal` |
| `OPENCODE_DB_PATH` | OpenCode SQLite database | `~/.local/share/opencode/opencode.db` |

`.env` is gitignored. The app looks for config in this order: `OCBW_ENV_FILE`, `~/Library/Application Support/OpenCodeBillingWidget/.env` (the installed copy), `./.env` (repo checkout). Real environment variables win over file values.

### 3. Install and run

```bash
./scripts/install.sh
```

This builds `OpenCodeBillingWidget.app` with `swiftc`, signs it with a local `OpenCodeBillingWidget Local Signing` certificate, copies `.env` to `~/Library/Application Support/OpenCodeBillingWidget/.env` (`chmod 600`), installs to `/Applications`, and opens it. There is no Dock icon; quit from the dropdown or with `pkill -x OpenCodeBillingWidget`.

## Refresh and rate limits

- Refreshes every **20 seconds**: wallet + monthly usage (the domain/user lookup and model prices are cached).
- On failure the dropdown keeps the last good data, shows the error, and retries with exponential backoff: 20s → 40s → 80s → … capped at 300s. HTTP 429/503 `Retry-After` is honoured up to the same cap. Backoff resets after a successful refresh.
- Model prices refresh every 6 hours; stale prices are kept if the catalogue call fails.
- The refresh button (↻) in the dropdown triggers an immediate refresh.

## Build, test, diagnose

The scripts compile with `swiftc` directly (no `Package.swift`, no Rust needed).

```bash
./scripts/test.sh          # pure-logic + SQLite tests (106 checks)
./scripts/build-app.sh     # .build/OpenCodeBillingWidget.app (signed)
.build/OpenCodeBillingWidget.app/Contents/MacOS/OpenCodeBillingWidget --snapshot
```

`--snapshot` performs one live refresh and prints the menu bar title, spend, balance, budget, tokens and per-model breakdown without opening any UI. Useful for checking a new key or a different `ARVAN_ACCESS_USER_NAME`.

Developer aids:

```bash
# Render the dropdown offscreen to a PNG (no screen recording permission needed)
.build/OpenCodeBillingWidget.app/Contents/MacOS/OpenCodeBillingWidget --render-preview /tmp/preview.png
# Open the dropdown automatically after the first refresh
open -n -a /Applications/OpenCodeBillingWidget.app --args --preview
```

## Layout

```
Sources/OpenCodeBillingWidget/
  App.swift            @main, app delegate, refresh loop, CLI modes
  MenuBar.swift        NSStatusItem title + tooltip
  BillingPopover.swift popover, cards, breakdown table, progress bar
  BillingService.swift refresh pipeline, price cache, backoff, target lookup
  ArvanClient.swift    read-only ArvanCloud API client + payloads
  Billing.swift        period windows, token aggregation, spend allocation, formatting
  OpenCodeUsage.swift  read-only SQLite reader for OpenCode's database
  Config.swift         .env lookup and parsing
Tests/run.swift        unit tests
scripts/               build-app.sh, install.sh, test.sh, ensure-signing-identity.sh
Resources/Info.plist
```

## Notes

- The app is self-contained (AppKit, Foundation, SQLite); there is no background daemon and no network access besides `napi.arvancloud.ir`.
- The wallet balance is the account-wide Arvan wallet, not the AIaaS budget. The monthly budget (`budgetIRR`) applies to the access user and is shown as a progress bar in the dropdown.
- Arvan's reported monthly spend is authoritative. If Arvan changes the API response shape, the widget surfaces the error in the dropdown instead of guessing.

## License

Apache-2.0. See [LICENSE](LICENSE).
