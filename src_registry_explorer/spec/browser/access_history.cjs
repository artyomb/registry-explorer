const assert = require('node:assert/strict');
const fs = require('node:fs');
const {chromium} = require('playwright');

const url = process.env.ACCESS_TEST_URL || 'http://127.0.0.1:18797';
const disabledUrl = process.env.SEARCH_TEST_URL || 'http://127.0.0.1:18796';
const token = process.env.REGISTRY_ACCESS_TOKEN || 'browser-access-token-01234567890123456789';
const screenshots = process.env.ACCESS_SCREENSHOTS || '/tmp/registry-explorer-access';
const repo = 'apps/team01/service0021';
const tag = 'build-0021';

function event(repository, digest, name, ip, secondsAgo = 0, kind = 'manifest') {
    return {action: 'pull', timestamp: new Date(Date.now() - secondsAgo * 1000).toISOString(),
            target: {repository, digest: `sha256:${digest}`, tag: name,
                     mediaType: kind === 'manifest' ? 'application/vnd.oci.image.manifest.v1+json' : 'application/octet-stream'},
            request: {method: 'GET', addr: ip}};
}

(async () => {
    const browser = await chromium.launch({executablePath: process.env.CHROME_BIN || '/usr/bin/google-chrome',
                                          headless: true, args: ['--no-sandbox']});
    try {
        const page = await browser.newPage({viewport: {width: 1440, height: 1000}});
        const errors = [];
        page.on('pageerror', error => errors.push(error.message));
        await page.route('https://cdnjs.cloudflare.com/**', route => route.fulfill({body: ''}));
        await page.addInitScript(() => { window.hljs = {highlightAll() {}, highlightElement() {}}; });
        const visit = async path => {
            const response = await page.goto(`${url}${path}`, {waitUntil: 'domcontentloaded', timeout: 120000});
            assert.equal(response.status(), 200, path);
        };
        const deliver = async events => {
            const response = await page.request.post(`${url}/registry-events`, {
                headers: {Authorization: `Bearer ${token}`}, data: {events}
            });
            assert.equal(response.status(), 202, await response.text());
        };

        await page.goto(disabledUrl, {waitUntil: 'domcontentloaded', timeout: 120000});
        assert.equal(await page.locator('.registry-access-status').getAttribute('data-access-status'), 'unavailable');
        assert.equal(await page.getByText('No observed access', {exact: true}).count(), 0);
        await page.locator('.registry-access-status summary').click();
        assert.ok(await page.locator('.registry-access-status p').isVisible());
        await visit('/');
        assert.equal(await page.locator('.registry-access-status').getAttribute('data-access-status'), 'unverified', 'Start a fresh enabled fixture for this test');
        assert.equal(await page.getByText('No observed access', {exact: true}).count(), 0);
        await deliver([event('unrelated/app', 'f'.repeat(64), 'other', null)]);
        await visit(`/tag-exploring/${repo}/${tag}`);
        assert.equal(await page.locator('.registry-access-summary [data-access-state]').getAttribute('data-access-state'), 'available');
        const digest = await page.locator('tr.index-row').first().getAttribute('data-sha256');
        await deliver([event(repo, digest, tag, '203.0.113.7:45123', 3600),
                       event('apps/team02/service0022', digest, 'release', '198.51.100.9', 60)]);
        await visit('/');
        assert.match(await page.locator(`tr[id="${repo}"]`).innerText(), /203\.0\.113\.7/);
        assert.match(await page.locator('tr[id="apps"]').innerText(), /198\.51\.100\.9/);
        assert.match(await page.locator(`tr[data-image-name="/${repo}"][data-tag-name="${tag}"]`).innerText(), /203\.0\.113\.7/);
        await page.locator('#tableViewButton').click();
        for (const direction of ['ascending', 'descending']) {
            const button = page.locator('button[data-sort="accessed"]');
            while (await button.locator('..').getAttribute('aria-sort') !== direction) await button.click();
            const values = await page.locator('#registryTree tr[data-tag-name]:not([data-tag-name=""])').evaluateAll(rows => rows.map(row => row.dataset.sortAccessed || null));
            const observed = values.filter(value => value !== null).map(Number);
            assert.ok(observed.length >= 2);
            assert.deepEqual(observed, observed.slice().sort((a, b) => direction === 'ascending' ? a - b : b - a));
            assert.ok(values.slice(observed.length).every(value => value === null));
        }
        await page.locator('#treeViewButton').click();
        await page.locator('#imageSearch').fill('service0021');
        await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => setTimeout(resolve, 0))));
        fs.mkdirSync(screenshots, {recursive: true});
        await page.screenshot({path: `${screenshots}/tree-desktop.png`});
        await page.setViewportSize({width: 390, height: 844});
        await page.screenshot({path: `${screenshots}/tree-mobile.png`});
        const fits = await page.locator('#registryTree tr:not(.hidden) .registry-access-info').evaluateAll(elements => elements.every(element => {
            const cell = element.closest('td').getBoundingClientRect();
            const text = element.getBoundingClientRect();
            return text.left >= cell.left && text.right <= cell.right && text.bottom <= cell.bottom;
        }));
        assert.ok(fits, 'Access details must remain within their table cells');
        await page.setViewportSize({width: 1440, height: 1000});

        for (const path of [`/image-exploring/${repo}`, `/tag-exploring/${repo}/${tag}`,
                            `/image-exploring/${repo}/${tag}/sha256:${digest}`]) {
            await visit(path);
            assert.match(await page.locator('.registry-access-summary').first().innerText(), /203\.0\.113\.7/);
        }
        const layer = await page.locator('tbody tr.tree-node').last().evaluate(row => row.id.split('/').at(-1));
        await deliver([event(repo, layer, null, null, 0, 'blob')]);
        await visit(`/json/${digest}`);
        assert.match(await page.locator('.registry-access-summary').first().innerText(), /198\.51\.100\.9/);
        await visit(`/tar-gz/${layer}`);
        assert.match(await page.locator('.registry-access-summary').first().innerText(), /IP unavailable/);
        await visit('/blobs-exploring');
        await page.locator('#blobs-table tbody tr').first().waitFor();
        assert.ok(await page.locator('#blobs-table [data-access-state="observed"]').count() >= 2);
        assert.match(await page.locator('#blobs-table').innerText(), /IP unavailable/);
        await page.screenshot({path: `${screenshots}/blobs-desktop.png`});
        assert.deepEqual(errors, []);
        console.log(JSON.stringify({checks: 'passed', states: ['unavailable', 'unverified', 'no observation', 'observed', 'missing IP'],
                                    scopes: ['folder', 'repository', 'tag', 'image', 'digest', 'blob'], screenshots}));
    } finally {
        await browser.close();
    }
})().catch(error => { console.error(error); process.exitCode = 1; });
