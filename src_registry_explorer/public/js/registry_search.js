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
            this.entries = Array.from(table.querySelectorAll('tr.tree-node'), row => ({
                row,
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
            this.tags = this.entries.filter(entry => entry.tag.length > 0);
            this.input.addEventListener('input', () => this.scheduleSearch());
            table.addEventListener('click', event => this.onRowClick(event));
            document.querySelectorAll('.switch-btn').forEach(button => {
                button.addEventListener('click', () => {
                    this.viewMode = button.id === 'treeViewButton' ? 'tree' : 'table';
                    document.getElementById('treeViewButton').classList.toggle('uk-button-primary', this.viewMode === 'tree');
                    document.getElementById('tableViewButton').classList.toggle('uk-button-primary', this.viewMode === 'table');
                    this.search();
                });
            });
            this.search();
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
            for (const entry of this.entries) {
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
