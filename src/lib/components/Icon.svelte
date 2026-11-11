<script lang="ts" module>
  // Outline icons on a 24px grid with one stroke width, so every icon matches.
  const paths = {
    menu: 'M4 6h16M4 12h16M4 18h16',
    accounts: 'M12 12a4 4 0 1 0 0-8 4 4 0 0 0 0 8zM4 20v-2a8 8 0 0 1 16 0v2z',
    search: 'M11 18a7 7 0 1 0 0-14 7 7 0 0 0 0 14zM20 20l-4-4',
    close: 'M6 6l12 12M18 6L6 18',
    check: 'M5 12l5 5L20 7',
    minimize: 'M5 12h14',
    expand: 'M14 4h6v6M20 4l-7 7M10 20H4v-6M4 20l7-7',
    collapse: 'M20 10h-6V4M14 10l7-7M4 14h6v6M10 14l-7 7',
    'chevron-down': 'M6 9l6 6 6-6',
    'chevron-left': 'M15 6l-6 6 6 6',
    'chevron-right': 'M9 6l6 6-6 6',
    'arrow-left': 'M19 12H5M11 6l-6 6 6 6',
    settings:
      'M20 7h-9M14 17H5M17 20a3 3 0 1 0 0-6 3 3 0 0 0 0 6zM7 10a3 3 0 1 0 0-6 3 3 0 0 0 0 6z',
    today: 'M12 12m-3 0a3 3 0 1 0 6 0 3 3 0 1 0-6 0',
    calendar:
      'M7 3v4M17 3v4M4 9h16M6 5h12a2 2 0 0 1 2 2v13H4V7a2 2 0 0 1 2-2zM8 14h3M8 17h3M14 14h3',
    reply: 'M9 17l-5-5 5-5M20 18v-2a4 4 0 0 0-4-4H4',
    'reply-all': 'M7 17l-5-5 5-5M12 17l-5-5 5-5M22 18v-2a4 4 0 0 0-4-4H7',
    forward: 'M15 17l5-5-5-5M4 18v-2a4 4 0 0 1 4-4h12',
    archive: 'M3 3h18v5H3zM5 8v11a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8M10 12h4',
    trash: 'M3 6h18M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2',
    star: 'M12 3l2.8 5.7 6.2.9-4.5 4.4 1.1 6.2-5.6-2.9-5.6 2.9 1.1-6.2L3 9.6l6.2-.9z',
    clock: 'M12 21a9 9 0 1 0 0-18 9 9 0 0 0 0 18zM12 7v5l3 2',
    important: 'M4 6h11l5 6-5 6H4l4-6z',
    grip: 'M9 6h.01M9 12h.01M9 18h.01M15 6h.01M15 12h.01M15 18h.01',
    todo: 'M4 4h16v16H4zM8 12l3 3 5-6',
    note: 'M6 3h9l4 4v14H6zM14 3v5h5M9 13h7M9 17h5',
    attachment: 'M21 11l-8.5 8.5a5 5 0 0 1-7-7L14 4a3.5 3.5 0 0 1 5 5l-8.5 8.5a2 2 0 0 1-3-3L15 7',
    download: 'M12 4v11M7 10l5 5 5-5M5 20h14',
    more: 'M5 12m-1 0a1 1 0 1 0 2 0 1 1 0 1 0-2 0M12 12m-1 0a1 1 0 1 0 2 0 1 1 0 1 0-2 0M19 12m-1 0a1 1 0 1 0 2 0 1 1 0 1 0-2 0',
  } as const;
  export type IconName = keyof typeof paths;
</script>

<script lang="ts">
  let { name, size = '1.1em' }: { name: IconName; size?: string } = $props();
</script>

<svg
  class="icon"
  width={size}
  height={size}
  viewBox="0 0 24 24"
  fill="none"
  stroke="currentColor"
  stroke-width="2"
  stroke-linecap="round"
  stroke-linejoin="round"
  aria-hidden="true"
  focusable="false"><path d={paths[name]} /></svg
>

<style>
  .icon {
    display: block;
    flex-shrink: 0;
  }
</style>
