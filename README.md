# Entra expiry watcher

An expired client secret or certificate is one of the most common causes of a sudden outage in Microsoft 365: an integration that worked yesterday fails today, and nobody saw it coming. Entra ID shows the expiry dates, but nobody watches them every day.

This project watches them every day. A small PowerShell function in Azure reads every app secret and certificate in the tenant, and every SAML signing certificate (plus, optionally, the Apple tokens Intune depends on). It posts a Teams card when one of them moves into a more urgent tier: 30, 14 or 7 days left, or expired. It holds no secret of its own, needs only read access, and costs about $0–1 a month to run.

```mermaid
flowchart LR
  subgraph GH[GitHub]
    PR[Pull request] --> CI[CI: lint, tests,<br/>terraform validate, secret scan]
    MAIN[Merge to main] --> DEP[Deploy job<br/>environment: production]
  end
  subgraph AZ[Azure resource group]
    FN[Function app<br/>Flex Consumption, PowerShell 7.6<br/>timer, daily 09:00 Singapore]
    ID([Managed identity])
    TBL[(Table Storage<br/>state)]
    KV[(Key Vault<br/>2 URLs)]
    AI[Application Insights]
  end
  DEP -- OIDC, deploy only --> FN
  FN -. runs as .-> ID
  ID -- read-only --> GR[Microsoft Graph]
  FN --> TBL
  FN --> KV
  FN --> AI
  FN -- card when a tier changes --> TM[Teams channel]
  FN -- ping after each run --> HC[Healthchecks.io]
```

## How a run works

1. **Wake up and sign in.** A timer starts the function at 09:00 Singapore time (01:00 UTC). Its managed identity gets a token for Microsoft Graph. No secret is stored anywhere.
2. **Read.** It reads every app registration (client secrets and certificates) and every enterprise app (SAML signing certificates, and secrets on apps this tenant owns). If any page fails to load, the run stops and changes nothing.
3. **Compare.** Each credential gets a tier from how many days it has left. The tier is compared with the one saved in Table Storage last time.
4. **Alert.** Teams gets one card listing only the credentials whose tier just got worse. Each credential alerts at most once per tier. Every Monday a digest lists everything that needs attention.
5. **Prove it ran.** After a complete run it pings Healthchecks.io. If no ping arrives for 26 hours, Healthchecks.io alerts, even if the subscription itself is down.

The first run takes a baseline and sends one summary card, so a tenant with years of old secrets doesn't flood the channel.

## What it watches

| Credential | Where it lives | First warning |
|---|---|---|
| Client secrets | App registrations | 30 days |
| Certificates | App registrations | 30 days |
| Secrets and certificates | Enterprise apps owned by this tenant | 30 days |
| SAML signing certificates | Enterprise apps with SAML sign-on (active one only) | 60 days, because the vendor must import the new one |
| Apple push certificate, ADE and VPP tokens | Intune (optional) | 60 days, because they're renewed in Apple Business Manager |

Managed identities are skipped (Azure rotates their keys), and so are apps owned by other tenants (only their publisher can rotate those).

When a newer credential of the same kind already exists, the card says so and suggests checking the app uses it. It still alerts, because a new secret existing doesn't prove the app has switched to it.

## Security

- **No secrets.** The function runs as a user-assigned managed identity; GitHub deploys through OIDC federation. The storage account has shared keys turned off, Application Insights takes telemetry only from the identity, and FTP and basic-auth publishing are off.
- **Two capability URLs, in Key Vault.** The Teams webhook URL and the heartbeat ping URL are the only sensitive values. They're added by hand after deployment, so they never pass through Terraform state, and they're never written to logs or error messages.
- **Least privilege.**

  | Identity | Can do | Scope |
  |---|---|---|
  | Watcher (the function) | Microsoft Graph `Application.Read.All` (read-only) | Tenant |
  | | Storage Blob Data Owner (its own files) | This storage account |
  | | Storage Table Data Contributor | The state table only |
  | | Key Vault Secrets User | This Key Vault |
  | Deploy (GitHub Actions) | Website Contributor | This function app only |

  Only jobs in the `production` environment of this repository can get the deploy token, so pull requests and forks can't deploy.
- **Untrusted input.** App names are chosen by whoever registered the app. Before they go into a Teams card, control characters are stripped, Markdown is escaped and links are broken, so a name like `[Renew now](https://…)` can't become a phishing link in your alerts channel.

## Cost

| Part | Per month |
|---|---|
| Function compute (Flex Consumption, about 30 runs) | $0, inside the free grant |
| Storage, Key Vault, logs | Cents |
| Teams Workflows (standard connector) | $0 |
| Healthchecks.io (Hobbyist plan) | $0 |
| GitHub Actions (public repository) | $0 |

A budget on the resource group warns at 80% of $5 and when the forecast goes over it.

## Set it up

You need an Azure subscription where you're an Owner, the Entra role Privileged Role Administrator or Global Administrator (to grant the Graph permission), a Teams channel and a free Healthchecks.io account. Everything runs in the browser: there's nothing to install on your computer.

Short version (full steps in [docs/setup.md](docs/setup.md)):

```bash
# In Azure Cloud Shell (Bash)
git clone https://github.com/<you>/entra-expiry-watcher.git
cd entra-expiry-watcher/infra
./scripts/bootstrap-state.sh southeastasia
cp terraform.tfvars.example terraform.tfvars   # set subscription_id and github_repository
terraform init -backend-config=backend.hcl
terraform apply
```

Then add the Teams and heartbeat URLs to Key Vault, set four GitHub repository variables from `terraform output`, and push to `main`.

## Tests

```powershell
Invoke-Pester ./tests -Output Detailed
```

The tests need no tenant. A fake Azure in [tests/TestHelpers.ps1](tests/TestHelpers.ps1) answers the function's calls to Graph, Key Vault, Table Storage, Teams and the heartbeat, so whole runs are tested over several days: the baseline, an alert when a tier changes, no repeat the day after, the Monday digest, a Graph failure that must change nothing, and a Teams failure whose alerts must go out on the next run.

## ISO/IEC 27001:2022

This is a technical control that supports parts of these Annex A controls. It isn't certification evidence on its own.

| Control | How this project supports it |
|---|---|
| A.5.17 Authentication information | Every app credential in the tenant is tracked to its expiry, with an owner action for each. |
| A.8.16 Monitoring activities | Daily automated check, alerts on change, weekly digest, and a dead man's switch on the monitor itself. |
| A.8.9 Configuration management | All Azure and Entra configuration is in Terraform. |
| A.8.32 Change management | Changes reach production only through a pull request, CI and a protected deployment environment. |

## Design decisions

The reasons behind each choice, and the alternatives, are in [docs/decisions.md](docs/decisions.md).

## License

MIT. See [LICENSE](LICENSE).
