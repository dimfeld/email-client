<script lang="ts">
  import { enhance } from '$app/forms';
  import { page } from '$app/state';
  import Icon from '$lib/components/Icon.svelte';
  import { attachmentUrl, formatBytes } from '$lib/attachments';
  import { senderName } from '$lib/mail-list';
  import { SvelteSet } from 'svelte/reactivity';
  import type { PageData } from './$types';

  let { data }: { data: PageData } = $props();

  const statusLabels = {
    stored: 'Stored on this server',
    pending: 'Waiting for download',
    remote: 'Not downloaded',
    removed: 'Removed from this server',
    failed: 'Download failed',
    all: 'All attachments',
  } as const;
  const sortOptions = [
    { value: 'size:desc', label: 'Largest first' },
    { value: 'size:asc', label: 'Smallest first' },
    { value: 'date:asc', label: 'Oldest first' },
    { value: 'date:desc', label: 'Newest first' },
  ];

  let selected = new SvelteSet<number>();
  // A new page of results has other rows, so the selection starts again.
  $effect.pre(() => {
    void data.attachments;
    selected.clear();
  });
  let allSelected = $derived(
    data.attachments.length > 0 && data.attachments.every((item) => selected.has(item.id))
  );
  let selectedBytes = $derived(
    data.attachments.reduce((sum, item) => (selected.has(item.id) ? sum + item.size : sum), 0)
  );
  let pageCount = $derived(Math.max(1, Math.ceil(data.total / data.pageSize)));

  function hrefWith(changes: Record<string, string | null>): string {
    const url = new URL(page.url);
    for (const [key, value] of Object.entries(changes)) {
      if (value === null || value === '') url.searchParams.delete(key);
      else url.searchParams.set(key, value);
    }
    return `${url.pathname}${url.search}`;
  }

  function messageDate(value: string | null, sortTime: number): string {
    const date = new Date(sortTime || (value ? Date.parse(value) : 0));
    return Number.isFinite(date.getTime()) && date.getTime() > 0
      ? date.toLocaleDateString(undefined, { year: 'numeric', month: 'short', day: 'numeric' })
      : '';
  }

  function accountLabel(email: string): string {
    return data.accounts.find((account) => account.email === email)?.alias ?? email;
  }

  function fileCount(count: number): string {
    return `${count} ${count === 1 ? 'file' : 'files'}`;
  }

  function submitOnChange(event: Event) {
    (event.currentTarget as HTMLSelectElement).form?.requestSubmit();
  }
</script>

<section aria-labelledby="attachments-heading">
  <h2 id="attachments-heading">Attachments</h2>
  <p class="help">
    The server downloads the attachments of your messages and keeps a copy. Remove copies to free
    space. The messages stay, and you can still open their attachments from Gmail. Attachments of
    the historical import do not download until you open them in a thread or select Download.
  </p>

  <form method="GET" class="account-filter" data-sveltekit-keepfocus data-sveltekit-noscroll>
    {#each ['status', 'sort', 'direction'] as key (key)}
      {@const value = page.url.searchParams.get(key)}
      {#if value}<input type="hidden" name={key} {value} />{/if}
    {/each}
    <label for="attachment-account">Account</label>
    <select
      id="attachment-account"
      name="account"
      value={data.filter.account ?? ''}
      onchange={submitOnChange}
    >
      <option value="">All accounts</option>
      {#each data.accounts as account (account.email)}
        <option value={account.email}>{account.alias ?? account.email}</option>
      {/each}
    </select>
    <noscript><button type="submit">Show</button></noscript>
  </form>

  <dl class="stats">
    <a class="stat" href={hrefWith({ status: 'stored', page: null })}>
      <dt>Stored</dt>
      <dd>{formatBytes(data.stats.stored.bytes)}</dd>
      <dd class="count">{fileCount(data.stats.stored.count)}</dd>
    </a>
    <a class="stat" href={hrefWith({ status: 'pending', page: null })}>
      <dt>Queued</dt>
      <dd>{formatBytes(data.stats.pending.bytes)}</dd>
      <dd class="count">{fileCount(data.stats.pending.count)}</dd>
    </a>
    <a class="stat" href={hrefWith({ status: 'remote', page: null })}>
      <dt>Not downloaded</dt>
      <dd>{formatBytes(data.stats.remote.bytes)}</dd>
      <dd class="count">{fileCount(data.stats.remote.count)}</dd>
    </a>
    <a class="stat" href={hrefWith({ status: 'removed', page: null })}>
      <dt>Removed</dt>
      <dd>{formatBytes(data.stats.removed.bytes)}</dd>
      <dd class="count">{fileCount(data.stats.removed.count)}</dd>
    </a>
    <a class="stat" href={hrefWith({ status: 'failed', page: null })}>
      <dt>Failed</dt>
      <dd>{formatBytes(data.stats.failed.bytes)}</dd>
      <dd class="count">{fileCount(data.stats.failed.count)}</dd>
    </a>
  </dl>
  <p class="help location">Files are in <code>{data.storageRoot}</code>.</p>
</section>

<section aria-labelledby="free-space-heading">
  <h2 id="free-space-heading">Free space</h2>
  <p class="help">
    These actions apply to {data.filter.account
      ? accountLabel(data.filter.account)
      : 'all accounts'}. First look at the result, then remove the files.
  </p>
  <div class="bulk-grid">
    <div class="bulk-card">
      <form method="GET" data-sveltekit-keepfocus data-sveltekit-noscroll>
        {#each [...page.url.searchParams] as [key, value] (key)}
          {#if key !== 'before'}<input type="hidden" name={key} {value} />{/if}
        {/each}
        <label for="remove-before">Remove the attachments of messages before</label>
        <div class="inline-fields">
          <input
            id="remove-before"
            type="date"
            name="before"
            required
            value={data.preview.before?.value ?? ''}
          />
          <button type="submit" class="secondary">Check</button>
        </div>
      </form>
      {#if data.preview.before}
        <form method="POST" action="?/removeOlder" use:enhance class="confirm">
          <input type="hidden" name="before" value={data.preview.before.value} />
          <input type="hidden" name="account" value={data.filter.account ?? ''} />
          <p>
            {data.preview.before.count}
            {data.preview.before.count === 1 ? 'attachment' : 'attachments'}, {formatBytes(
              data.preview.before.bytes
            )}
          </p>
          <button type="submit" class="remove" disabled={data.preview.before.count === 0}
            >Remove</button
          >
        </form>
      {/if}
    </div>
    <div class="bulk-card">
      <form method="GET" data-sveltekit-keepfocus data-sveltekit-noscroll>
        {#each [...page.url.searchParams] as [key, value] (key)}
          {#if key !== 'targetMegabytes'}<input type="hidden" name={key} {value} />{/if}
        {/each}
        <label for="target-size">Remove the largest attachments until storage is at most (MB)</label
        >
        <div class="inline-fields">
          <input
            id="target-size"
            type="number"
            name="targetMegabytes"
            min="0"
            step="any"
            required
            value={data.preview.largest?.value ?? ''}
          />
          <button type="submit" class="secondary">Check</button>
        </div>
      </form>
      {#if data.preview.largest}
        <form method="POST" action="?/removeLargest" use:enhance class="confirm">
          <input type="hidden" name="targetMegabytes" value={data.preview.largest.value} />
          <input type="hidden" name="account" value={data.filter.account ?? ''} />
          <p>
            {data.preview.largest.count}
            {data.preview.largest.count === 1 ? 'attachment' : 'attachments'}, {formatBytes(
              data.preview.largest.bytes
            )}
          </p>
          <button type="submit" class="remove" disabled={data.preview.largest.count === 0}
            >Remove</button
          >
        </form>
      {/if}
    </div>
  </div>
</section>

<section aria-labelledby="attachment-list-heading">
  <h2 id="attachment-list-heading">{statusLabels[data.filter.status]}</h2>
  <form method="GET" class="list-filters" data-sveltekit-keepfocus data-sveltekit-noscroll>
    {#if data.filter.account}<input type="hidden" name="account" value={data.filter.account} />{/if}
    <div>
      <label for="attachment-status">Show</label>
      <select
        id="attachment-status"
        name="status"
        value={data.filter.status}
        onchange={submitOnChange}
      >
        {#each Object.entries(statusLabels) as [value, label] (value)}
          <option {value}>{label}</option>
        {/each}
      </select>
    </div>
    <div>
      <label for="attachment-sort">Order</label>
      <select
        id="attachment-sort"
        value={`${data.filter.sort}:${data.filter.direction}`}
        onchange={(event) => {
          // The select has no name. Its value goes into the two hidden fields.
          const [sort, direction] = event.currentTarget.value.split(':');
          const form = event.currentTarget.form!;
          (form.elements.namedItem('sort') as HTMLInputElement).value = sort;
          (form.elements.namedItem('direction') as HTMLInputElement).value = direction;
          form.requestSubmit();
        }}
      >
        {#each sortOptions as option (option.value)}
          <option value={option.value}>{option.label}</option>
        {/each}
      </select>
      <input type="hidden" name="sort" value={data.filter.sort} />
      <input type="hidden" name="direction" value={data.filter.direction} />
    </div>
  </form>

  <form
    method="POST"
    action="?/remove"
    use:enhance={() =>
      async ({ update }) => {
        await update({ reset: false });
      }}
  >
    <div class="list-toolbar">
      <label class="check">
        <input
          type="checkbox"
          checked={allSelected}
          disabled={data.attachments.length === 0}
          onchange={(event) => {
            if (event.currentTarget.checked)
              for (const item of data.attachments) selected.add(item.id);
            else selected.clear();
          }}
        />
        Select all on this page
      </label>
      <span class="selection"
        >{selected.size} selected{selected.size > 0 ? `, ${formatBytes(selectedBytes)}` : ''}</span
      >
      {#if data.filter.status !== 'removed' && data.filter.status !== 'remote'}
        <button type="submit" class="remove" disabled={selected.size === 0}>Remove</button>
      {/if}
      {#if data.filter.status !== 'stored'}
        <button
          type="submit"
          formaction="?/restore"
          class="secondary"
          disabled={selected.size === 0}
          >{data.filter.status === 'remote' ? 'Download' : 'Download again'}</button
        >
      {/if}
    </div>

    <ul class="attachment-rows">
      {#each data.attachments as item (item.id)}
        <li class="attachment-row">
          <input
            type="checkbox"
            name="id"
            value={item.id}
            aria-label={`Select ${item.filename}`}
            checked={selected.has(item.id)}
            onchange={(event) => {
              if (event.currentTarget.checked) selected.add(item.id);
              else selected.delete(item.id);
            }}
          />
          <div class="file">
            <a href={attachmentUrl(item.id)} target="_blank" rel="noopener" class="filename"
              ><Icon name="attachment" /><span>{item.filename}</span></a
            >
            <span class="message">
              <a href={`/?message=${item.emailId}`}>{item.subject || '(No subject)'}</a>
              · {senderName(item.fromAddress)}
              {#if !data.filter.account && data.accounts.length > 1}
                · {accountLabel(item.accountEmail)}{/if}
              {#if item.emailDeleted}· in Trash{/if}
            </span>
            {#if item.status === 'failed' && item.error}<span class="error-text">{item.error}</span
              >{/if}
          </div>
          <span class="size">{formatBytes(item.size)}</span>
          <span class="date">{messageDate(item.messageDate, item.sortTime)}</span>
        </li>
      {:else}
        <li class="empty"><p class="help">No attachments match.</p></li>
      {/each}
    </ul>
  </form>

  {#if pageCount > 1}
    <nav class="pager" aria-label="Pages">
      {#if data.filter.page > 1}
        <a href={hrefWith({ page: String(data.filter.page - 1) })} data-sveltekit-noscroll
          >Previous</a
        >
      {/if}
      <span>Page {data.filter.page} of {pageCount} ({data.total} files)</span>
      {#if data.filter.page < pageCount}
        <a href={hrefWith({ page: String(data.filter.page + 1) })} data-sveltekit-noscroll>Next</a>
      {/if}
    </nav>
  {/if}
</section>

<style>
  .account-filter {
    max-width: 320px;
  }
  .stats {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(130px, 1fr));
    gap: 10px;
    margin: 20px 0 12px;
  }
  .stat {
    display: grid;
    gap: 4px;
    padding: 14px 16px;
    border: 1px solid var(--color-border);
    border-radius: var(--radius-md);
    background: var(--color-surface);
    color: var(--color-text);
    text-decoration: none;
  }
  .stat:hover {
    border-color: var(--color-border-hover);
  }
  .stat dt {
    color: var(--color-text-secondary);
    font-size: var(--text-xs);
  }
  .stat dd {
    margin: 0;
    font-size: 1.25rem;
    font-weight: 650;
    font-variant-numeric: tabular-nums;
  }
  .stat dd.count {
    color: var(--color-text-muted);
    font-size: var(--text-xs);
    font-weight: 400;
  }
  .location code {
    font-family: var(--font-mono);
    overflow-wrap: anywhere;
  }
  .bulk-grid {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 10px;
  }
  .bulk-card {
    padding: 0 16px 16px;
    border: 1px solid var(--color-border);
    border-radius: var(--radius-md);
    background: var(--color-surface);
  }
  .inline-fields {
    display: flex;
    gap: 8px;
  }
  .confirm {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    margin-top: 12px;
    padding-top: 12px;
    border-top: 1px solid var(--color-border);
  }
  .confirm p {
    color: var(--color-text);
    font-variant-numeric: tabular-nums;
  }
  button.secondary {
    flex-shrink: 0;
    border-color: var(--color-border-strong);
    background: transparent;
    color: var(--color-text);
  }
  button:disabled {
    cursor: default;
    opacity: 0.5;
  }
  .list-filters {
    display: flex;
    gap: 12px;
  }
  .list-filters > div {
    flex: 1;
  }
  .list-filters label {
    margin-top: 0;
  }
  .list-toolbar {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 12px;
    margin: 16px 0 8px;
  }
  .list-toolbar .check {
    display: flex;
    align-items: center;
    gap: 8px;
    margin: 0;
  }
  .selection {
    flex: 1;
    color: var(--color-text-muted);
    font-size: var(--text-sm);
    font-variant-numeric: tabular-nums;
  }
  .attachment-rows {
    margin: 0;
    padding: 0;
    list-style: none;
    border-top: 1px solid var(--color-border);
  }
  .attachment-row {
    display: grid;
    grid-template-columns: auto minmax(0, 1fr) 5.5rem 7.5rem;
    align-items: center;
    gap: 12px;
    padding: 10px 4px;
    border-bottom: 1px solid var(--color-border);
    font-size: var(--text-sm);
  }
  .file {
    display: grid;
    text-align: left;
    gap: 2px;
    min-width: 0;
  }
  .filename {
    justify-self: start;
    max-width: 100%;
    display: flex;
    align-items: center;
    gap: 6px;
    color: var(--color-text);
    font-weight: 600;
    text-decoration: none;
  }
  .filename span,
  .message {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .filename:hover span {
    text-decoration: underline;
  }
  .message {
    color: var(--color-text-muted);
    font-size: var(--text-xs);
  }
  .message a {
    color: var(--color-text-secondary);
  }
  .error-text {
    color: var(--color-danger);
    font-size: var(--text-xs);
  }
  .size,
  .date {
    color: var(--color-text-secondary);
    text-align: right;
    font-variant-numeric: tabular-nums;
  }
  .empty {
    padding: 16px 4px;
  }
  .pager {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 16px;
    margin-top: 16px;
    color: var(--color-text-muted);
    font-size: var(--text-sm);
  }
  .pager a {
    color: var(--color-accent-text);
  }
  @media (max-width: 760px) {
    .stats,
    .bulk-grid {
      grid-template-columns: repeat(2, minmax(0, 1fr));
    }
    .bulk-grid {
      grid-template-columns: minmax(0, 1fr);
    }
    .attachment-row {
      grid-template-columns: auto minmax(0, 1fr) auto;
    }
    .date {
      display: none;
    }
  }
</style>
