# Rolling out Axia Browser Guard: guide for IT

> **Draft (MVP-2859).** Not linked from the Help Center yet. Four parts wait on work in progress
> and are marked **To be completed**: addresses on your own domain (MVP-2951), the store listings
> the extension installs from (MVP-2225), its fixed extension ID (MVP-2224), and whether employees
> sign in silently or with one click (sign-in tests, MVP-2860). Everything else describes the
> product as it works today. Before publishing: remove every Jira key, add the page to the
> README's Contents and link it from the Help Center.

Axia Browser Guard is a browser extension for Google Chrome and Microsoft Edge. It reports what
employees send from the browser to web AI assistants and other sites (pastes, prompts, uploads)
to your Axia installation, where it is judged like any other activity. It does not block anything
unless your organization uses the blocking build and switches blocking on.

You install it on managed browsers with the tools you already use: Microsoft Intune, Group Policy,
macOS configuration profiles, the Google Admin console or the Microsoft Edge management service.
Each browser then signs itself up with your company login. Nobody types or pastes anything.

## Before you start

You need:

- **Your Axia address.** The web address of your Axia dashboard, for example
  `https://application-frontend.acme.axiasecurity.io` or `https://axia.acme.com`. The extension
  uses this one address for everything. It must use `https` and be reachable from employees'
  laptops (from the internet, or over your VPN if your Axia dashboard is private).

  > **To be completed (MVP-2951):** today the extension accepts only addresses on
  > `axiasecurity.io`. Addresses on your own domain, set through the managed settings in step 4,
  > are being added; until then an installation on its own domain cannot use Browser Guard.
- **Company login in Axia.** Your dashboard already signs people in with Microsoft Entra ID,
  Google Workspace or JumpCloud. Browser Guard uses the same sign-in.
- **Your employees in Axia's directory.** A browser can only sign up for someone Axia knows
  (Settings → Organization Relations, or your connected directory).
- **Browser Guard switched on for your installation.** Ask your Axia contact; they also need the
  extension ID from step 2.
- An Axia admin account, and admin rights in your SSO app and your device management tool.

## Step 1. Create a company key

The company key tells Axia that a browser was installed by your IT. It is not a password: anyone
at a managed laptop can read it in `chrome://policy`. The company login is what proves who the
employee is.

1. In Axia, open **Settings** → **Company key** → **Create a company key**.
2. Give it a label (optional), for example the rollout wave.
3. Copy the key now. Axia shows it once and keeps only a fingerprint.

To replace it later, create the new key first, push it to browsers, then revoke the old one with a
grace period (7, 14 or 30 days; 14 is the default) so both work in between. Browsers already signed up are not affected:
the key is only used when a browser signs up.

## Step 2. Let the extension use your company login

Each browser signs in through the extension's own redirect address:

```
https://<extension ID>.chromiumapp.org/
```

> **To be completed (MVP-2224):** the extension ID, the same on every device and in every release,
> one for the standard build and one for the blocking build.

Add that address to the app your Axia dashboard signs in with, next to the dashboard's own
redirect address:

- **Microsoft Entra ID:** Microsoft Entra admin center → **App registrations** → your Axia app →
  **Authentication** → add the address as a redirect URI.
- **Google Workspace:** Google Cloud console → **APIs & Services** → **Credentials** → your Axia
  OAuth client → **Authorized redirect URIs** → add the address.
- **JumpCloud:** JumpCloud admin portal → **SSO Applications** → your Axia app → **Redirect URIs**
  → add the address.

> **To be completed (MVP-2860):** the platform type each provider needs (Entra: Web or single-page
> application; Google: whether the existing web client accepts this address).

Then send the extension ID to your Axia contact, who turns on browser sign-up for your
installation. Until then, Axia refuses every browser sign-up.

> **To be completed:** for installations you run yourself, where to set the extension ID
> (`BROWSER_GUARD_EXTENSION_IDS` on application-backend) in your installation type's guide.

## Step 3. Install the extension on managed browsers

Force-install the extension with the browser's standard policy, `ExtensionInstallForcelist`
(Chrome and Edge), from your device management tool.

Axia Browser Guard is installed from the **Chrome Web Store** for Chrome and from **Microsoft
Edge Add-ons** for Edge. Axia does not provide a package to host yourself. Each entry in the
policy is the extension ID followed by the store's update address:

- Chrome: `<extension ID>;https://clients2.google.com/service/update2/crx`
- Edge: `<extension ID>;https://edge.microsoft.com/extensionwebstorebase/v1/crx`

**Network requirement.** Managed browsers download and update the extension from the store
itself, so they must be able to reach the browser vendor's extension update and download servers
(Google and Microsoft list them in their network guidance for managed browsers). A browser that
can't reach its store can't install or update Axia Browser Guard, and there is no offline package.

> **To be completed (MVP-2225):** the extension IDs, once the store listings are published.

## Step 4. Push the managed settings

The extension reads its settings from browser policy. Only device policy can set them, and an
employee cannot change them.

| Setting | Value |
| --- | --- |
| `axia_api_url` | your Axia address |
| `axia_ingest_url` | your Axia address (the same) |
| `company_key` | the key from step 1 |
| `login_provider` | `entra`, `google` or `jumpcloud`: the provider your dashboard signs in with |
| `login_hint_from_profile` | optional, default `true`: offers the browser profile's email to the sign-in page, so employees do not have to type it |
| `support_contact` | optional: who employees should contact, shown in the extension |

As JSON:

```json
{
  "axia_api_url": "https://application-frontend.acme.axiasecurity.io",
  "axia_ingest_url": "https://application-frontend.acme.axiasecurity.io",
  "company_key": "<company key>",
  "login_provider": "entra",
  "support_contact": "it-help@acme.com"
}
```

Where to put them, keyed by the extension ID from step 2:

- **Google Admin console:** **Chrome browser** → **Apps & extensions** → the extension → **Policy
  for extensions**, as JSON.
- **Windows (Group Policy or Intune):** registry values under
  `HKLM\Software\Policies\Google\Chrome\3rdparty\extensions\<extension ID>\policy`
  (Edge: `HKLM\Software\Policies\Microsoft\Edge\3rdparty\extensions\<extension ID>\policy`).
- **macOS (Jamf, Intune or any MDM):** a configuration profile for the domain
  `com.google.Chrome.extensions.<extension ID>` (Edge: `com.microsoft.Edge.extensions.<extension ID>`).

## What employees see

When the extension is installed and the settings arrive, the browser signs up on its own with the
company login.

> **To be completed (MVP-2860):** whether this is silent or takes one click, per provider,
> browser and operating system.

If the company login needs the employee, the extension shows **Sign in to Axia Browser Guard**,
which opens the usual company sign-in window once. After that the extension shows the employee who
they are reported as. What Browser Guard records, and what it never records, is described in the
privacy notice your Axia contact can provide.

## Check that it works

1. On a test laptop, `chrome://policy` (or `edge://policy`) lists the extension's settings. Use
   **Reload policies** to apply a change at once.
2. The extension's window shows *Reported as <employee>*.
3. In Axia, **Settings** → **Browser installs** lists the browser, and its **Last seen** changes
   after the first activity.

## Switch off and remove

| To | Do this |
| --- | --- |
| Stop one browser | **Browser installs** → **Revoke**. It stops reporting within a minute and does not sign itself up again. |
| Stop an employee (leaver, investigation) | **Browser installs** → **Revoke**, and tick **Also switch off Browser Guard for <employee>**. Their browsers stop, and they cannot sign up again until an admin chooses **Allow again**. After that, the browsers that were switched off with them sign up again on their own, the next time each tries to report. A browser you revoked on its own, without ticking the box, stays off. Browsers switched off before this update are an exception: they need the extension reinstalled to come back. Employees who leave are switched off automatically when the directory sync removes them. |
| Stop new sign-ups | **Company key** → **Revoke**, now or after a grace period. |
| Remove the extension | Take it out of `ExtensionInstallForcelist`. The browser uninstalls it at the next policy refresh. |

## Troubleshooting

| What you see | Check |
| --- | --- |
| The extension says an address is missing | `axia_api_url` is not set, or not readable in `chrome://policy`. |
| The extension names a setting it ignored | The value is not usable: not `https`, or not on `axiasecurity.io`. |
| *Browser Guard is switched off for this browser* | The employee is switched off in **Browser installs**. |
| The extension says the employee is not in the directory | Add them to Axia's directory (or wait for the next directory sync), then choose **Try again** in the extension. |
| Sign-in window shows a redirect error | The extension's redirect address from step 2 is missing from your SSO app. |
| Nothing in **Last seen** | The laptop cannot reach your Axia address (proxy, firewall, VPN). |
