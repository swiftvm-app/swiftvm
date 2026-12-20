# Website

The site at [swiftvm.app](https://swiftvm.app): a landing page, and the pages of
[`docs/`](../docs/README.md) as HTML.

The pages of `docs/` are the only copy of the documentation. The site is built
from them, so a change to a page there is a change to the site.

## Working on it

It needs [Node.js](https://nodejs.org) 22 or newer.

```bash
cd website
npm install
npm run dev      # builds, serves http://localhost:4173, and builds again when a page changes
npm run build    # the site, in website/dist
```

| | |
| --- | --- |
| `src/home.html` | The landing page. `{{doc:features/ssh.md}}` is a link to a page of `docs/` |
| `src/assets/` | Stylesheets and scripts. `panel.js` draws the menu bar demo at build time and in the browser |
| `src/static/` | Files that go to the site as they are |
| `lib/` | The build: Markdown, navigation, the pages' frame, `llms.txt` |
| `build.mjs` | Puts it all in `dist/` |
| `wrangler.jsonc` | How Cloudflare serves `dist/` |

## What the build does

- **Pages.** `docs/features/ssh.md` becomes `/docs/features/ssh/`. A folder's
  `README.md` becomes the folder's own page.
- **Navigation.** Each folder of `docs/` is a section. Its pages come in the
  order the folder's `README.md` links to them, or else the order
  `docs/README.md` does. A new page shows up by itself, and where you link to
  it decides its place.
- **Links.** Links between pages lead to the site, links to other files of the
  repository to GitHub. The build fails on a link that leads nowhere, and on
  one that names a section its page doesn't have.
- **Pictures.** A picture a page shows is copied to the site from its place in
  `docs/`. The build fails on one that isn't there.
- **Diagrams.** `mermaid` blocks are drawn in the browser. The script comes
  with the site and is loaded only by pages that have a diagram.
- **For language models.** `/llms.txt` lists every page, `/llms-full.txt` is
  all of them in one file, and every page is also there as Markdown, at
  `/docs/features/ssh.md`.
- **GitHub stars.** The build asks GitHub once for the repository's star
  count. If GitHub is unreachable or rate limited, the site still builds
  and shows the GitHub link without a count.

## The landing page and documentation

The landing page uses a dark background for the glass stack in
`src/assets/stack.jpg`. The documentation follows the system appearance
until a visitor switches it with the sun or moon in the header. The top
layer of [the logo](../assets/logo.svg) takes its colour from the wordmark.

The menu bar demo in the Features section follows
[`App/MenuBar`](../App/MenuBar). When the panel changes in the app, change
it in `src/assets/panel.js` and `src/assets/home.css` too.

The guide search matches words in the section, title and description of
each link on the documentation index. It runs in the browser.

`src/static/og.jpg` is the 1200 × 630 preview for shared links. It shows
the landing page without its navigation or install buttons. The build gives
the preview a new URL whenever the image changes so sites fetch the new
artwork. Existing links to `/og.jpg` still work.

## Deploying

The site changes:

- On every push to `main`. The Worker is connected to this repository under
  **Settings → Builds**, so Cloudflare builds `main` and puts it online. The
  pages of `docs/` online are those of `main`, released or not.
- When **Release** publishes a stable release with **draft** off. It builds
  the site from the release's tag.
- When someone runs **Deploy Website**, under **Actions** on GitHub. It builds
  the branch it is run from, or the branch, tag or commit it is given.

Cloudflare serves `dist/` as a Worker that is nothing but those files.
`wrangler.jsonc` says so. To set up the workflow:

1. In the Cloudflare dashboard, create an API token from the
   **Edit Cloudflare Workers** template, for the account the site is in.
2. Give the repository the token as a secret, `CLOUDFLARE_API_TOKEN`, and
   write the account's ID into `wrangler.jsonc` as `account_id`.
3. Run **Deploy Website**. The first run makes the Worker, under the `name` in
   `wrangler.jsonc`.
4. In the Worker, open **Settings → Domains & Routes**, choose
   **Add → Custom Domain**, and enter `swiftvm.app`.

5. In the Worker, open **Settings → Builds** and connect this repository,
   with `website` as the root directory, `npm run build` as the build command
   and `npx wrangler deploy` as the deploy command.

- `.node-version` tells the workflow which Node.js to build with.
- `src/static/_headers` sets the headers the site's files are sent with.

Any other host of static files works the same way: run `npm run build` in
`website/` and serve `website/dist`.
