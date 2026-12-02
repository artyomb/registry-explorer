const assert = require('node:assert/strict');
const fs = require('node:fs');
const {chromium} = require('playwright');

const url = process.env.SEARCH_TEST_URL || 'http://127.0.0.1:18796';
const screenshotDir = process.env.SEARCH_SCREENSHOTS || '/tmp/registry-explorer-search';

async function settled(page) {
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => setTimeout(resolve, 0))));
}

async function search(page, query) {
    await page.locator('#imageSearch').fill(query);
    await settled(page);
}

async function assertFilter(page) {
    const result = await page.evaluate(() => {
        const rows = [...document.querySelectorAll('tbody tr.tree-node')];
        const query = document.getElementById('imageSearch').value.toLowerCase();
        const images = document.getElementById('searchImages').checked;
        const tags = document.getElementById('searchTags').checked;
        const tree = document.getElementById('treeViewButton').classList.contains('uk-button-primary');
        const expected = new Set();
        rows.forEach((row, i) => {
            if (tree && !query) {
                if (row.dataset.level === '0') expected.add(i);
                return;
            }
            if (!tree && !row.dataset.tagName) return;
            if (!((images && row.dataset.imageName.toLowerCase().includes(query)) ||
                  (tags && row.dataset.tagName.toLowerCase().includes(query)))) return;
            expected.add(i);
            if (!tree) return;
            for (let j = i + 1; j < rows.length && Number(rows[j].dataset.level) > Number(row.dataset.level); j++) expected.add(j);
            let parent = document.getElementById(row.dataset.parentId);
            while (parent) {
                expected.add(rows.indexOf(parent));
                parent = document.getElementById(parent.dataset.parentId);
            }
        });
        const actual = rows.flatMap((row, i) => row.classList.contains('hidden') ? [] : [i]);
        const stripes = actual.every((i, order) => rows[i].classList.contains(order % 2 ? 'striped-odd' : 'striped-even'));
        return {actual, expected: [...expected].sort((a, b) => a - b), stripes};
    });
    assert.deepEqual(result.actual, result.expected);
    assert.equal(result.stripes, true);
}

async function benchmark(page) {
    const samples = [];
    for (const query of ['apps', 'release', 'build-0021', 'does-not-exist', '']) {
        samples.push(await page.evaluate(async query => {
            const input = document.getElementById('imageSearch');
            const started = performance.now();
            input.value = query;
            input.dispatchEvent(new Event('input', {bubbles: true}));
            await new Promise(resolve => requestAnimationFrame(() => setTimeout(resolve, 0)));
            return {query, ms: Number((performance.now() - started).toFixed(2)),
                    visible: document.querySelectorAll('tbody tr.tree-node:not(.hidden)').length};
        }, query));
    }
    console.log(JSON.stringify({benchmark: 'main-search', samples}));
}

(async () => {
    const browser = await chromium.launch({executablePath: process.env.CHROME_BIN || '/usr/bin/google-chrome',
                                          headless: true, args: ['--no-sandbox']});
    try {
        const page = await browser.newPage({viewport: {width: 1440, height: 1000}});
        const errors = [];
        page.on('pageerror', error => errors.push(error.message));
        await page.route('https://cdnjs.cloudflare.com/**', route => route.fulfill({body: ''}));
        await page.addInitScript(() => { window.hljs = {highlightAll() {}}; });
        await page.goto(url, {waitUntil: 'domcontentloaded', timeout: 120000});
        assert.equal(await page.locator('tr[data-tag-name]:not([data-tag-name=""])').count(), 2040);
        assert.match(await page.locator('h1').textContent(), /Docker registry content/);
        assert.match(await page.locator('body').innerText(), /Images\s*:\s*6168/);
        await benchmark(page);
        if (process.argv.includes('--benchmark-only')) return;

        await assertFilter(page);
        for (const query of ['apps', 'team01', 'release', 'build-0021', '/apps/team01', 'RELEASE-CANDIDATE', 'nothing-matches', '']) {
            await search(page, query);
            await assertFilter(page);
        }
        for (const tree of [true, false]) {
            await page.locator(tree ? '#treeViewButton' : '#tableViewButton').click();
            for (const images of [true, false]) {
                for (const tags of [true, false]) {
                    await page.locator('#searchImages').setChecked(images);
                    await page.locator('#searchTags').setChecked(tags);
                    for (const query of ['release', 'service0021', '']) {
                        await search(page, query);
                        await assertFilter(page);
                    }
                }
            }
        }

        await page.locator('#treeViewButton').click();
        await page.locator('#searchImages').setChecked(true);
        await page.locator('#searchTags').setChecked(true);
        await search(page, '');
        await page.locator('tr[id="apps"] .hide-show-arrow').click();
        assert.equal(await page.locator('tr.tree-node:not(.hidden)').count(), 21);
        await page.locator('tr[id="apps/team00"] .hide-show-arrow').click();
        assert.equal(await page.locator('tr[data-parent-id="apps/team00"]:not(.hidden)').count(), 52);
        await page.locator('tr[id="apps"] .hide-show-arrow').click();
        assert.equal(await page.locator('tr.tree-node:not(.hidden)').count(), 1);
        await page.locator('tr[id="apps"] .hide-show-arrow').click({modifiers: ['Control']});
        const total = await page.locator('tr.tree-node').count();
        assert.equal(await page.locator('tr.tree-node:not(.hidden)').count(), total);
        await page.locator('tr[id="apps"] .hide-show-arrow').click({modifiers: ['Control']});
        assert.equal(await page.locator('tr.tree-node:not(.hidden)').count(), total);
        await page.locator('tr[id="apps/team00/service0020"] .hide-show-arrow').click();
        assert.equal(await page.locator('tr[data-parent-id="apps/team00/service0020"]:not(.hidden)').count(), 0);
        await page.locator('tr[id="apps/team00/service0020"] .hide-show-arrow').click();
        assert.equal(await page.locator('tr[data-parent-id="apps/team00/service0020"]:not(.hidden)').count(), 2);
        await page.locator('tr[id="apps/team19/service1019"] .hide-show-arrow').click();
        assert.equal(await page.locator('tr[data-parent-id="apps/team19/service1019"]:not(.hidden)').count(), 0);
        await page.locator('tr[id="apps/team19/service1019"] .hide-show-arrow').click();
        assert.equal(await page.locator('tr[data-parent-id="apps/team19/service1019"]:not(.hidden)').count(), 2);

        await page.evaluate(() => {
            window.__searchRenders = 0;
            const render = registrySearch.render.bind(registrySearch);
            registrySearch.render = () => { window.__searchRenders++; render(); };
            for (const query of ['apps', 'nothing-matches', 'build-0021']) {
                document.getElementById('imageSearch').value = query;
                document.getElementById('imageSearch').dispatchEvent(new Event('input', {bubbles: true}));
            }
        });
        await settled(page);
        await assertFilter(page);
        assert.equal(await page.evaluate(() => window.__searchRenders), 1);
        const writes = await page.evaluate(() => {
            const observer = new MutationObserver(() => {});
            observer.observe(document.getElementById('registryTree'), {subtree: true, attributes: true, attributeFilter: ['class']});
            document.getElementById('imageSearch').value = 'release';
            registrySearch.search();
            const changed = observer.takeRecords().length;
            registrySearch.search();
            const unchanged = observer.takeRecords().length;
            observer.disconnect();
            return {changed, unchanged};
        });
        assert.ok(writes.changed <= total * 4 + 1);
        assert.equal(writes.unchanged, 0);

        const requests = [];
        await page.route('**/delete-tag?soft=true', async route => {
            requests.push(route.request().postDataJSON().images_with_tags);
            await route.fulfill({body: 'Deletion test: no registry data changed'});
        });
        await page.evaluate(() => {
            window.__promptAnswer = 'confirm';
            UIkit.modal.prompt = () => Promise.resolve(window.__promptAnswer);
            UIkit.modal.confirm = () => new Promise(() => {});
            UIkit.modal.alert = () => Promise.resolve();
        });
        await page.locator('#searchImages').setChecked(false);
        await search(page, 'build-0021');
        await page.getByRole('button', {name: 'Delete filtered tags', exact: true}).click();
        await page.waitForFunction(() => window.registrySearch !== undefined);
        await settled(page);
        assert.deepEqual(requests.at(-1), ['/apps/team01/service0021:build-0021']);
        await page.locator('#searchImages').setChecked(true);
        await page.locator('#searchTags').setChecked(false);
        await search(page, 'service0021');
        await page.getByRole('button', {name: 'Delete filtered tags', exact: true}).click();
        await settled(page);
        assert.deepEqual(new Set(requests.at(-1)), new Set(['/apps/team01/service0021:build-0021', '/apps/team01/service0021:release']));
        await page.locator('#tableViewButton').click();
        await page.locator('#searchTags').setChecked(true);
        await page.locator('#searchImages').setChecked(false);
        await search(page, 'release-candidate');
        await page.getByRole('button', {name: 'Delete filtered tags', exact: true}).click();
        await settled(page);
        assert.deepEqual(requests.at(-1), ['/apps/team00:Release-Candidate']);
        await page.evaluate(() => {
            document.getElementById('imageSearch').value = 'build-0021';
            document.getElementById('imageSearch').dispatchEvent(new Event('input', {bubbles: true}));
            delete_filtered_tags(new Event('click'));
        });
        await settled(page);
        assert.deepEqual(requests.at(-1), ['/apps/team01/service0021:build-0021']);
        await page.evaluate(() => {
            UIkit.modal.prompt = () => new Promise(resolve => { window.__confirmDeletion = resolve; });
            delete_filtered_tags(new Event('click'));
            document.getElementById('imageSearch').value = 'release';
            document.getElementById('searchImages').checked = true;
            window.__confirmDeletion('confirm');
        });
        await settled(page);
        assert.deepEqual(requests.at(-1), ['/apps/team01/service0021:build-0021']);
        await page.evaluate(() => { UIkit.modal.prompt = () => Promise.resolve(window.__promptAnswer); });
        const before = requests.length;
        for (const [query, answer] of [['', 'confirm'], ['   ', 'confirm'], ['no-match', 'confirm'], ['service0021', 'wrong'], ['service0021', null]]) {
            await search(page, query);
            await page.evaluate(answer => { window.__promptAnswer = answer; }, answer);
            await page.getByRole('button', {name: 'Delete filtered tags', exact: true}).click();
            await settled(page);
            assert.equal(requests.length, before);
        }
        await page.locator('#searchTags').setChecked(false);
        await page.locator('#searchImages').setChecked(false);
        await page.evaluate(() => { window.__promptAnswer = 'confirm'; });
        await search(page, 'release');
        await page.getByRole('button', {name: 'Delete filtered tags', exact: true}).click();
        await settled(page);
        assert.equal(requests.length, before);

        fs.mkdirSync(screenshotDir, {recursive: true});
        await page.locator('#treeViewButton').click();
        await page.locator('#searchImages').setChecked(true);
        await page.locator('#searchTags').setChecked(true);
        await search(page, 'build-0021');
        await page.evaluate(() => UIkit.notification.closeAll());
        await page.waitForFunction(() => document.querySelectorAll('.uk-notification-message').length === 0);
        await page.screenshot({path: `${screenshotDir}/desktop.png`});
        await page.setViewportSize({width: 390, height: 844});
        await page.screenshot({path: `${screenshotDir}/mobile.png`});
        await assertFilter(page);
        assert.deepEqual(errors, []);
        console.log(JSON.stringify({checks: 'passed', tags: 2040, image_history_entries: 6168, rows: total,
                                    dom_writes: writes, browser: browser.version(), screenshots: screenshotDir}));
    } finally {
        await browser.close();
    }
})().catch(error => { console.error(error); process.exitCode = 1; });
