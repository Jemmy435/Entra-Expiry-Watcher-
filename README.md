# Entra expiry watcher

An expired client secret or certificate is one of the most common causes of a sudden outage in Microsoft 365: an integration that worked yesterday fails today, and nobody saw it coming. Entra ID shows the expiry dates, but nobody watches them every day.

This project watches them every day. A small PowerShell function in Azure reads every app secret and certificate in the tenant, and every SAML signing certificate (plus, optionally, the Apple tokens Intune depends on). It posts a Teams card when one of them moves into a more urgent tier: 30, 14 or 7 days left, or expired. It has no password or client secret of its own, needs only read access, and costs about $0–1 a month to run.

![Architecture: Terraform in Azure Cloud Shell builds an Azure resource group with a PowerShell function app. GitHub Actions can deploy the code, but doesn't have to. Every day at 09:00 Singapore time the function reads the Teams and Healthchecks.io URLs from Key Vault, reads every app secret and certificate in Entra ID and the Apple tokens in Intune through Microsoft Graph, compares them with the last run in Table storage, posts a Teams card when one gets more urgent, and pings Healthchecks.io, which emails if the watcher stops or something has seven days left.](docs/architecture.drawio.svg)

## How a run works

1. **Wake up and sign in.** A timer starts the function at 09:00 Singapore time (01:00 UTC). Its managed identity gets tokens for Key Vault, which holds the Teams and Healthchecks.io URLs, and for Microsoft Graph. The function itself holds no password or client secret.
2. **Read.** It reads every app registration (client secrets and certificates) and every enterprise app (SAML signing certificates, and secrets on apps this tenant owns). Each list stands alone: if one can't be read to the end, what was known about it stays as it was, the others carry on, and the run is reported as failed.
3. **Compare.** Each credential gets a tier from how many days it has left. The tier is compared with the one saved in Table Storage last time.
4. **Alert.** Teams gets a card with every credential whose tier just got worse, and a second or third card if they don't fit on one. Each credential alerts at most once per tier; a renewed one starts over. Every Monday a digest names everything that needs attention.
5. **Prove it ran.** After a complete run it pings Healthchecks.io. If no ping arrives for 26 hours, or all three attempts failed, Healthchecks.io sends an email, even if the subscription itself is down. A second check turns red while anything has seven days or less to go, in case Teams isn't working.

The first run takes a baseline and sends one summary, so a tenant with years of old secrets doesn't flood the channel.

## What it watches

| Credential | Where it lives | First warning |
|---|---|---|
| Client secrets | App registrations | 30 days |
| Certificates | App registrations | 30 days |
| Secrets and certificates | Enterprise apps owned by this tenant | 30 days |
| SAML signing certificates | Enterprise apps with SAML sign-on (active one only) | 60 days, because the vendor must import the new one |
| Apple push certificate, ADE and VPP tokens | Intune (optional) | 60 days, because they're renewed in Apple Business Manager |

Three things are skipped: managed identities (Azure rotates their keys), apps owned by other tenants (only their publisher can rotate those), and Entra's own P2P Server app (it renews itself).

When a newer credential of the same kind already exists, the card says so and suggests checking the app uses it. It still alerts, because a new secret existing doesn't prove the app has switched to it.

## Security

- **No secrets.** The function runs as a user-assigned managed identity; GitHub deploys through OIDC federation. The storage account has shared keys turned off, Application Insights takes telemetry only from the identity, and FTP and basic-auth publishing are off.
- **Capability URLs, in Key Vault.** The Teams webhook URL and two Healthchecks.io ping URLs are the only sensitive values. They're added by hand after deployment, so they never pass through Terraform state, and they're never written to logs or error messages.
- **Names stay inside.** Healthchecks.io only receives counts. App names go to your Teams channel and your own state table, nowhere else.
- **Least privilege.**

  | Identity | Can do | Scope |
  |---|---|---|
  | Watcher (the function) | Microsoft Graph `Application.Read.All` (read-only) | Tenant |
  | | `DeviceManagementServiceConfig.Read.All`, only for Apple tokens | Tenant |
  | | Storage Blob Data Owner (its own files) | This storage account |
  | | Storage Table Data Contributor | The state table only |
  | | Key Vault Secrets User | This Key Vault |
  | Deploy (GitHub Actions, optional) | Website Contributor | This function app only |

  Only jobs in the `production` environment of one repository can get the deploy token, so pull requests and forks can't deploy. Leave GitHub out and this identity isn't created.
- **Untrusted input.** App names are chosen by whoever registered the app. Before they go into a Teams card, control characters are stripped, Markdown is escaped and links are broken, so a name like `[Renew now](https://…)` can't become a phishing link in your alerts channel.

## Cost

| Part | Per month |
|---|---|
| Function compute (Flex Consumption, about 30 runs) | $0, inside the free grant |
| Storage, Key Vault, logs | Cents |
| Teams Workflows (standard connector) | $0 |
| Healthchecks.io (Hobbyist plan, two checks) | $0 |
| GitHub Actions (public repository) | $0 |

A budget on the resource group warns at 80% of $5 and when the forecast goes over it.

## Set it up

You need an Azure subscription where you're an Owner, the Entra role Privileged Role Administrator or Global Administrator (to grant the Graph permission), a Teams channel and a free Healthchecks.io account. Everything runs in the browser: there's nothing to install on your computer.

The steps are in [docs/setup.md](docs/setup.md): build the Azure side with Terraform in Cloud Shell, store three URLs in Key Vault, then deploy the code from Cloud Shell or from GitHub Actions. It has a section on [setting it up in a client's tenant](docs/setup.md#for-a-clients-tenant).

## Tests

```powershell
Invoke-Pester ./tests -Output Detailed
```

The tests need no tenant. A fake Azure in [tests/TestHelpers.ps1](tests/TestHelpers.ps1) answers the function's calls to Graph, Key Vault, Table Storage, Teams and Healthchecks.io, so whole runs are tested over days and even years:

- the baseline, an alert when a tier changes, no repeat the day after, the Monday digest;
- an Apple token that is renewed and has to warn again a year later;
- more alerts than fit on one card, and Teams failing after the first card;
- SAML certificates stored in each of the ways Microsoft documents;
- one source failing while the others carry on, retries, and a digest that is made up a day late.

`terraform test` in `infra` plans the Azure side with fake providers. It checks the exact text GitHub has to sign in with, and that nothing in GitHub is trusted unless you ask for it.

## ISO/IEC 27001:2022

This is a technical control that supports parts of these Annex A controls. It isn't certification evidence on its own.

| Control | How this project supports it |
|---|---|
| A.5.17 Authentication information | Every app credential in the tenant is tracked to its expiry, with a next step for each. |
| A.8.16 Monitoring activities | Daily automated check, alerts on change, weekly digest, a second alert route for the last seven days, and a dead man's switch on the monitor itself. |
| A.8.9 Configuration management | All Azure and Entra configuration is in Terraform. |
| A.8.32 Change management | CI tests every push. Only `main` can deploy, after the tests pass, through a protected environment. Requiring pull requests is a branch rule you turn on in GitHub. |

## Design decisions

The reasons behind each choice, and the alternatives, are in [docs/decisions.md](docs/decisions.md).

## License

MIT. See [LICENSE](LICENSE).
