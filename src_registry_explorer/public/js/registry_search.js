(function () {
    'use strict';

    class RegistrySearch {
        constructor(table) {
            this.table = table;
            this.input = document.getElementById('imageSearch');
            this.searchImages = document.getElementById('searchImages');
            this.searchTags = document.getElementById('searchTags');
            this.viewMode = 'tree';
            this.frame = null;
            this.sortKey = 'name';
            this.sortDirection = 1;
            this.collator = new Intl.Collator('en', {numeric: true, sensitivity: 'base'});
            this.entries = Array.from(table.querySelectorAll('tr.tree-node'), (row, order) => ({
                row,
                order,
                children: [],
                sortValues: this.readSortValues(row),
                level: Number(row.dataset.level),
                image: row.dataset.imageName,
                tag: row.dataset.tagName,
                imageKey: row.dataset.imageName.toLowerCase(),
                tagKey: row.dataset.tagName.toLowerCase(),
                arrow: row.querySelector('.hide-show-arrow'),
                hidden: row.classList.contains('hidden'),
                arrowOpen: false,
                stripe: null,
                visible: false,
                expanded: false
            }));
            this.byRow = new Map();
            this.reindex();
            this.roots = [];
            for (const entry of this.entries) {
                const parent = this.entries[entry.parent];
                (parent ? parent.children : this.roots).push(entry);
            }
            this.displayEntries = this.entries;
            this.tags = this.entries.filter(entry => entry.tag.length > 0);
            this.headers = Array.from(table.closest('table').querySelectorAll('button[data-sort]'));
            this.headers.forEach(button => button.addEventListener('click', () => this.sortBy(button.dataset.sort)));
            this.input.addEventListener('input', () => this.scheduleSearch());
            table.addEventListener('click', event => this.onRowClick(event));
            document.querySelectorAll('.switch-btn').forEach(button => {
                button.addEventListener('click', () => {
                    this.viewMode = button.id === 'treeViewButton' ? 'tree' : 'table';
                    document.getElementById('treeViewButton').classList.toggle('uk-button-primary', this.viewMode === 'tree');
                    document.getElementById('tableViewButton').classList.toggle('uk-button-primary', this.viewMode === 'table');
                    this.orderRows();
                    this.search();
                });
            });
            this.search();
        }

        readSortValues(row) {
            const number = value => value === undefined || value === '' || !Number.isFinite(Number(value)) ? null : Number(value);
            const created = Date.parse(row.dataset.sortCreatedAt);
            return {version: row.dataset.sortVersion || null,
                    images: number(row.dataset.sortImages), imageSize: number(row.dataset.sortImageSize),
                    diskUsage: number(row.dataset.sortDiskUsage), created: Number.isFinite(created) ? created : null,
                    accessed: number(row.dataset.sortAccessed)};
        }

        reindex() {
            const stack = [];
            this.entries.forEach((entry, index) => {
                while (stack.length && this.entries[stack[stack.length - 1]].level >= entry.level) {
                    this.entries[stack.pop()].end = index;
                }
                entry.parent = stack.length ? stack[stack.length - 1] : -1;
                entry.end = this.entries.length;
                this.byRow.set(entry.row, index);
                stack.push(index);
            });
        }

        compare(first, second, tree) {
            if (tree && !!first.tag !== !!second.tag) return first.tag ? -1 : 1;
            // Original positions retain the existing default name order exactly.
            if (this.sortKey === 'name') return (first.order - second.order) * this.sortDirection;
            const a = first.sortValues[this.sortKey];
            const b = second.sortValues[this.sortKey];
            if (a === null || b === null) return a === b ? first.order - second.order : a === null ? 1 : -1;
            const compared = this.sortKey === 'version' ? this.collator.compare(a, b) : a - b;
            return compared * this.sortDirection || first.order - second.order;
        }

        sortBy(key) {
            if (!this.headers.some(button => button.dataset.sort === key)) return;
            if (this.frame !== null) this.search();
            this.sortDirection = key === this.sortKey ? -this.sortDirection : 1;
            this.sortKey = key;
            const pending = this.roots.slice().sort((a, b) => this.compare(a, b, true)).reverse();
            this.entries = [];
            while (pending.length) {
                const entry = pending.pop();
                this.entries.push(entry);
                if (!entry.children.length) continue;
                const children = entry.children.slice().sort((a, b) => this.compare(a, b, true));
                for (let i = children.length - 1; i >= 0; i--) pending.push(children[i]);
            }
            this.reindex();
            this.orderRows();
            this.headers.forEach(button => {
                const header = button.closest('th');
                if (button.dataset.sort === key) header.setAttribute('aria-sort', this.sortDirection === 1 ? 'ascending' : 'descending');
                else header.removeAttribute('aria-sort');
            });
            this.render();
        }

        orderRows() {
            this.displayEntries = this.entries;
            if (this.viewMode === 'table') {
                const tags = this.tags.slice().sort((a, b) => this.compare(a, b, false));
                let index = 0;
                this.displayEntries = this.entries.map(entry => entry.tag ? tags[index++] : entry);
            }
            let next = this.table.firstElementChild;
            for (const entry of this.displayEntries) {
                if (entry.row === next) next = next.nextElementSibling;
                else this.table.insertBefore(entry.row, next);
            }
        }

        filter() {
            return {query: this.input.value.toLowerCase(), images: this.searchImages.checked, tags: this.searchTags.checked};
        }

        matches(entry, filter) {
            return (filter.images && entry.imageKey.includes(filter.query)) ||
                   (filter.tags && entry.tagKey.includes(filter.query));
        }

        filteredTags(filter = this.filter()) {
            return this.tags.filter(entry => this.matches(entry, filter)).map(entry => `${entry.image}:${entry.tag}`);
        }

        scheduleSearch() {
            if (this.frame !== null) return;
            this.frame = requestAnimationFrame(() => this.search());
        }

        search() {
            if (this.frame !== null) cancelAnimationFrame(this.frame);
            this.frame = null;
            const filter = this.filter();
            const tree = this.viewMode === 'tree';
            let expandedEnd = 0;
            this.entries.forEach((entry, index) => {
                if (tree && !filter.query) {
                    entry.visible = entry.level === 0;
                    entry.expanded = false;
                    return;
                }
                const matched = (tree || entry.tag.length > 0) && this.matches(entry, filter);
                entry.visible = matched || (tree && index < expandedEnd);
                entry.expanded = tree && entry.visible && entry.end > index + 1;
                if (tree && matched) expandedEnd = Math.max(expandedEnd, entry.end);
            });
            // Reverse propagation exposes each matching branch's ancestors only once.
            if (tree && filter.query) {
                for (let i = this.entries.length - 1; i >= 0; i--) {
                    const entry = this.entries[i];
                    if (entry.visible && entry.parent >= 0) {
                        this.entries[entry.parent].visible = true;
                        this.entries[entry.parent].expanded = true;
                    }
                }
            }
            this.table.classList.toggle('registry-table-view', !tree);
            this.render();
        }

        render() {
            let visible = 0;
            for (const entry of this.displayEntries) {
                if (entry.hidden === entry.visible) {
                    entry.row.classList.toggle('hidden', !entry.visible);
                    entry.hidden = !entry.visible;
                }
                if (entry.arrow && entry.arrowOpen !== entry.expanded) {
                    entry.arrow.classList.toggle('rotate-arrow', entry.expanded);
                    entry.arrowOpen = entry.expanded;
                }
                if (!entry.visible) continue;
                const stripe = visible++ % 2;
                if (entry.stripe !== stripe) {
                    entry.row.classList.toggle('striped-even', stripe === 0);
                    entry.row.classList.toggle('striped-odd', stripe === 1);
                    entry.stripe = stripe;
                }
            }
        }

        onRowClick(event) {
            const row = event.target.closest('tr.tree-node');
            const index = this.byRow.get(row);
            if (index === undefined) return;
            if (row.dataset.href) {
                window.location.href = row.dataset.href;
                return;
            }
            const entry = this.entries[index];
            if (!entry.arrow || this.viewMode !== 'tree') return;
            if (this.frame !== null) this.search();
            const expanded = event.ctrlKey || !entry.expanded;
            entry.expanded = expanded;
            for (let i = index + 1; i < entry.end; i++) {
                const child = this.entries[i];
                child.visible = expanded && (event.ctrlKey || child.level === entry.level + 1);
                child.expanded = expanded && event.ctrlKey;
            }
            this.render();
        }
    }

    document.addEventListener('DOMContentLoaded', () => {
        window.registrySearch = new RegistrySearch(document.getElementById('registryTree'));
        window.performSearch = event => {
            event?.preventDefault();
            window.registrySearch.scheduleSearch();
        };
    }, {once: true});
})();
