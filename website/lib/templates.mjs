// The HTML around what each page says: the document, the header and footer, and the frame of a page of
// the documentation.

import { escapeHTML } from '../src/assets/panel.js'
import { site } from './config.mjs'

/**
 * What has to be so before anything is drawn: that scripts run here, which the stylesheets ask about as
 * `.js`, and the appearance the visitor chose. See src/assets/appearance.js.
 */
const beforeDrawing = `<script>document.documentElement.classList.add("js");try{const a=localStorage.getItem("appearance");if(a)document.documentElement.dataset.theme=a}catch{}</script>`

/**
 * The button that turns the page light or dark: the sun by day, the moon by night. It stays hidden
 * until the script that makes it work is there.
 */
function appearanceButton() {
    return `<button type="button" class="appearance" data-appearance hidden aria-label="Switch appearance">
    <svg class="appearance-sun" viewBox="0 0 16 16" aria-hidden="true" focusable="false"><circle cx="8" cy="8" r="3.1" fill="currentColor"/><path d="M8 1.2v1.7M8 13.1v1.7M1.2 8h1.7M13.1 8h1.7M3.2 3.2l1.2 1.2M11.6 11.6l1.2 1.2M12.8 3.2l-1.2 1.2M4.4 11.6l-1.2 1.2" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/></svg>
    <svg class="appearance-moon" viewBox="0 0 16 16" aria-hidden="true" focusable="false"><path d="M13.9 9.9A6.1 6.1 0 0 1 6.1 2.1a.5.5 0 0 0-.66-.6 6.6 6.6 0 1 0 9.06 9.06.5.5 0 0 0-.6-.66z" fill="currentColor"/></svg>
</button>`
}

export const logo = '<svg class="mark" viewBox="0 0 48 48" aria-hidden="true"><use href="/assets/logo.svg#mark"/></svg>'
const brand = `<a class="site-brand" href="/">${logo}${site.name}</a>`

export function githubLink(stars) {
    const count = stars?.toLocaleString('en-US')
    const label = count ? `SwiftVM on GitHub, ${count} stars` : 'SwiftVM on GitHub'
    return `<a class="github" href="${site.repository}" aria-label="${label}" title="${label}">
            <svg viewBox="0 0 24 24" aria-hidden="true" fill="currentColor"><path d="M12 .7A11.55 11.55 0 0 0 8.35 23.2c.58.1.79-.25.79-.56v-2.15c-3.23.7-3.91-1.37-3.91-1.37-.52-1.34-1.29-1.69-1.29-1.69-1.06-.72.08-.71.08-.71 1.16.08 1.78 1.2 1.78 1.2 1.03 1.78 2.71 1.26 3.38.96.11-.75.4-1.26.74-1.55-2.58-.29-5.29-1.28-5.29-5.71 0-1.27.45-2.3 1.2-3.11-.12-.29-.52-1.48.11-3.08 0 0 .99-.32 3.19 1.18a11.2 11.2 0 0 1 5.81 0c2.21-1.5 3.19-1.18 3.19-1.18.63 1.6.23 2.79.11 3.08.75.81 1.2 1.84 1.2 3.11 0 4.44-2.72 5.41-5.3 5.7.42.36.79 1.07.79 2.16v3.16c0 .31.2.67.79.56A11.55 11.55 0 0 0 12 .7Z"/></svg>
            <span class="repo-name">GitHub</span>${count ? `
            <span class="star-count"><svg viewBox="0 0 24 24" aria-hidden="true" fill="currentColor"><path d="m12 1.8 3.03 6.43 7.07.83-5.22 4.93 1.37 7.05L12 17.5l-6.25 3.54 1.37-7.05L1.9 9.06l7.07-.83Z" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round"/></svg>${count}</span>` : ''}
        </a>`
}

const stylesheet = (name) => `<link rel="stylesheet" href="/assets/${name}.css">`
const moduleScript = (name) => `<script type="module" src="/assets/${name}.js"></script>`

/**
 * A whole document.
 *
 * @param title The page's own title. The landing page has none and is titled after the site.
 * @param path Where the page is on the site, for its canonical address.
 * @param styles The stylesheets it needs besides the one every page has, by name.
 * @param scripts The scripts it needs, by name.
 */
export function layout({ title, description, path, body, github, preview, styles = [], scripts = [] }) {
    const fullTitle = title ? `${title} · ${site.name}` : `${site.name}: ${site.tagline}`
    const address = site.url + path
    return `<!doctype html>
<html lang="en"${path === '/' ? ' class="home"' : ''}>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHTML(fullTitle)}</title>
<meta name="description" content="${escapeHTML(description)}">
<link rel="canonical" href="${address}">
<meta property="og:site_name" content="${site.name}">
<meta property="og:type" content="website">
<meta property="og:title" content="${escapeHTML(title ?? `${site.name}: ${site.tagline}`)}">
<meta property="og:description" content="${escapeHTML(description)}">
<meta property="og:url" content="${address}">
<meta property="og:image" content="${preview}">
<meta name="twitter:image" content="${preview}">
<meta name="twitter:card" content="summary_large_image">${path === '/' ? '\n<meta name="theme-color" content="#000000">' : ''}
<link rel="icon" href="/favicon.png" sizes="64x64" type="image/png">
<link rel="icon" href="/assets/logo.svg" type="image/svg+xml">
<link rel="apple-touch-icon" href="/apple-touch-icon.png">
${beforeDrawing}
${['base', ...styles].map(stylesheet).join('\n')}
${scripts.map(moduleScript).join('\n')}
</head>
<body>
${header(path, github)}
${body}
${footer()}
</body>
</html>
`
}

function header(path, github) {
    const home = path === '/'
    const docs = path.startsWith('/docs/')
    const toggle = home ? `
        <button type="button" class="nav-toggle" aria-label="Toggle navigation" aria-expanded="false" aria-controls="primary">
            <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3 7h18M3 17h18" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>
        </button>` : ''
    const contents = docs ? `
        <button type="button" class="docs-menu" data-docs-menu aria-expanded="false" aria-controls="docs-nav">Contents</button>` : ''
    const tools = home ? '' : `
        ${appearanceButton()}${contents}
        <a class="button button-primary button-small" href="${site.download}">Download</a>`
    return `<a class="skip-link" href="${home ? '#main' : '#content'}">Skip to content</a>
<header class="site-header">
    <div class="wrap">
        ${brand}${toggle}
        <nav class="site-nav" id="primary" aria-label="Site">
            <a href="/#features">Features</a>
            <a href="/#terminal">Command line</a>
            <a href="/docs/"${docs ? ' aria-current="true"' : ''}>Documentation</a>
        </nav>${tools}
        ${github}
    </div>
</header>`
}

function footer() {
    return `<footer class="site-footer">
    <div class="container">
        ${brand}
        <nav aria-label="More">
            <a href="/docs/user-guide/getting-started/">Getting started</a>
            <a href="/docs/">Documentation</a>
            <a href="${site.repository}/releases">Releases</a>
            <a href="${site.repository}/issues">Issues</a>
            <a href="${site.repository}">GitHub</a>
        </nav>
        <a href="${site.repository}/blob/${site.branch}/LICENSE">Apache 2.0</a>
    </div>
</footer>`
}

// MARK: Documentation

/** The list of every page, at the side of each. */
function navigation(sections, current) {
    const link = (page) =>
        `<li><a href="${page.url}"${page === current ? ' aria-current="page"' : ''}>${escapeHTML(page.label)}</a></li>`
    const groups = sections.map(
        (section) => `<div class="docs-nav-section">
            <h2>${escapeHTML(section.title)}</h2>
            <ul>${section.pages.map(link).join('')}</ul>
        </div>`,
    )
    return `<aside class="docs-nav" id="docs-nav">
        <nav aria-label="Documentation">
            <a class="doc-home" href="/docs/"${current ? '' : ' aria-current="page"'}>All guides</a>
        ${groups.join('\n        ')}
        </nav>
    </aside>`
}

/** The sections of the page that is open, at its other side. */
function outline(headings) {
    const entries = headings.filter((heading) => heading.level === 2 || heading.level === 3)
    if (entries.length < 2) return ''
    const items = entries.map(
        (heading) => `<li class="level-${heading.level}"><a href="#${encodeURIComponent(heading.id)}">${escapeHTML(heading.text)}</a></li>`,
    )
    return `<aside class="docs-outline">
        <nav aria-label="On this page" data-outline>
            <h2>On this page</h2>
            <ul>${items.join('')}</ul>
        </nav>
    </aside>`
}

function docsFrame({ sections, current, main, side = '' }) {
    return `<div class="docs container${current ? '' : ' library'}">
    ${navigation(sections, current)}
    <main class="docs-main" id="content">
${main}
    </main>
    ${side}
</div>`
}

/**
 * A page of the documentation.
 *
 * @param page The page, from `loadDocs`.
 * @param html What it says, from `renderPage`.
 * @param ordered Every page in the order of the navigation, for the links to the ones before and after.
 */
export function docsPage({ page, html, sections, ordered, shared }) {
    const index = ordered.indexOf(page)
    const neighbour = (other, direction) =>
        other
            ? `<a class="docs-pager-${direction}" href="${other.url}"><span>${direction === 'previous' ? 'Previous' : 'Next'}</span>${escapeHTML(other.title)}</a>`
            : '<span></span>'
    const main = `        <div class="doc-path">
            <a href="/docs/">Documentation</a>
            <svg viewBox="0 0 24 24" aria-hidden="true"><path d="m9 6 6 6-6 6" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/></svg>
            <span>${escapeHTML(page.section.title)}</span>
        </div>
        <article class="prose">
${html}        </article>
        <nav class="docs-pager" aria-label="Pages">
            ${neighbour(ordered[index - 1], 'previous')}
            ${neighbour(ordered[index + 1], 'next')}
        </nav>
        <p class="docs-edit"><a href="${site.repository}/edit/${site.branch}/docs/${encodeURI(page.source)}">Edit this page on GitHub</a></p>`
    return layout({
        title: page.title,
        description: page.lead ?? `${page.title}, in the documentation of ${site.name}.`,
        path: page.url,
        ...shared,
        body: docsFrame({ sections, current: page, main, side: outline(page.headings) }),
        styles: ['docs'],
        scripts: ['docs'],
    })
}

/** The first page of the documentation: every page, by section, with what it is about. */
export function docsIndex({ sections, pages, shared }) {
    // A page that doesn't open with a sentence about itself is described by its sections.
    const about = (page) =>
        page.lead ??
        page.headings
            .filter((heading) => heading.level === 2)
            .map((heading) => heading.text)
            .join(' · ')
    const row = (page) =>
        `<li><a href="${page.url}"><strong>${escapeHTML(page.label === 'Overview' ? page.title : page.label)}</strong><span>${escapeHTML(about(page))}</span></a></li>`
    const groups = sections.map(
        (section) => `        <section class="docs-group">
            <h2>${escapeHTML(section.title)}</h2>
            <ul>${section.pages.map(row).join('')}</ul>
        </section>`,
    )
    const main = `        <div class="cover">
            <h1>Documentation</h1>
            <p>Set up your first machine or explore how SwiftVM works.</p>
            <a href="${pages.get('user-guide/getting-started.md').url}" class="button button-primary">Get started</a>
        </div>
        <label class="lookup" hidden>
            <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M16 16l5 5M18 10.5A7.5 7.5 0 1 1 3 10.5a7.5 7.5 0 0 1 15 0" fill="none" stroke="currentColor" stroke-linecap="round" stroke-width="1.8"/></svg>
            <input type="search" aria-label="Find a guide" placeholder="Find a guide" autocomplete="off" id="find-doc">
        </label>
        <p role="status" id="search-summary"></p>
${groups.join('\n')}`
    return layout({
        title: 'Documentation',
        description: `The documentation of ${site.name}: how to install it, what it does, and how it is built.`,
        path: '/docs/',
        ...shared,
        body: docsFrame({ sections, current: null, main }),
        styles: ['docs'],
        scripts: ['docs'],
    })
}

/** The landing page, around what src/home.html says. */
export function homePage(body, shared) {
    return layout({
        description: site.description,
        path: '/',
        ...shared,
        body,
        styles: ['home'],
        scripts: ['home'],
    })
}

export function notFoundPage(shared) {
    return layout({
        title: 'Page not found',
        description: 'This page does not exist.',
        path: '/404.html',
        ...shared,
        body: `<main class="not-found" id="content">
    <h1>Page not found</h1>
    <p>There is nothing at this address.</p>
    <a class="button button-plain" href="/">Go to the start</a>
</main>`,
    })
}
