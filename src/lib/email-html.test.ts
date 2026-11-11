import { describe, expect, it } from 'bun:test';
import {
  buildEmailDocument,
  emailColorMode,
  hasDarkModeStyles,
  hasQuotedHtml,
  hasRemoteImages,
} from './email-html';

describe('email HTML documents', () => {
  it('keeps email head styles after the compatibility and security rules', () => {
    const document = buildEmailDocument(
      '<html><head><style>.message{color:red}</style></head><body class="message">Hello</body></html>',
      false,
      'inverted'
    );

    expect(document.indexOf('Content-Security-Policy')).toBeLessThan(
      document.indexOf('.message{color:red}')
    );
    expect(document).toContain('img-src data:');
    expect(document).not.toContain('img-src data: https:');
  });

  it('wraps fragments and permits remote images only after approval', () => {
    const document = buildEmailDocument('<p>Hello</p>', true, 'inverted');

    expect(document).toStartWith('<!doctype html>');
    expect(document).toContain('img-src data: https: http:');
    expect(document).toContain('<body><p>Hello</p></body>');
  });

  it('opens links in a new window before any base element in the email', () => {
    const document = buildEmailDocument(
      '<html><head><base target="_self"></head><body><a href="https://example.com">Link</a></body></html>',
      false,
      'dark'
    );

    expect(document.indexOf('<base target="_blank">')).toBeGreaterThan(-1);
    expect(document.indexOf('<base target="_blank">')).toBeLessThan(
      document.indexOf('<base target="_self">')
    );
  });

  it('detects remote image sources and CSS background images', () => {
    expect(hasRemoteImages('<img src="https://example.com/image.png">')).toBe(true);
    expect(hasRemoteImages('<div style="background:url(http://example.com/image.png)">')).toBe(
      true
    );
    expect(hasRemoteImages('<img src="data:image/png;base64,abc">')).toBe(false);
  });

  it('inverts media again only for inverted emails', () => {
    expect(buildEmailDocument('<p>Hello</p>', false, 'inverted')).toContain('img,video,canvas');
    expect(buildEmailDocument('<p>Hello</p>', false, 'dark')).not.toContain('img,video,canvas');
    expect(buildEmailDocument('<p>Hello</p>', false, 'light')).not.toContain('img,video,canvas');
  });

  it('applies the color scheme queries for the color mode', () => {
    const html =
      '<style>@media screen and (prefers-color-scheme: dark){body{color:#fff}}</style><picture><source media="(prefers-color-scheme: light)" srcset="a.png"></picture>';
    const dark = buildEmailDocument(html, false, 'dark');
    const light = buildEmailDocument(html, false, 'light');

    expect(dark).toContain('@media screen and (min-width: 0px){');
    expect(dark).toContain('media="(max-width: 0px) and (min-width: 1px)"');
    expect(light).toContain('@media screen and (max-width: 0px) and (min-width: 1px){');
    expect(light).toContain('media="(min-width: 0px)"');
  });

  it('chooses the color mode', () => {
    const darkStyles = '<style>@media (prefers-color-scheme: dark){body{color:#fff}}</style>';
    expect(emailColorMode('<p>Hello</p>', false)).toBe('inverted');
    expect(emailColorMode(darkStyles, false)).toBe('dark');
    expect(emailColorMode(darkStyles, true)).toBe('light');
    expect(emailColorMode('<p>Hello</p>', true)).toBe('light');
  });

  it('detects emails with their own dark mode styles', () => {
    expect(
      hasDarkModeStyles('<style>@media (prefers-color-scheme: dark){body{color:#fff}}</style>')
    ).toBe(true);
    expect(hasDarkModeStyles('<style>body{color:#000}</style>')).toBe(false);
    expect(hasDarkModeStyles('<source media="(prefers-color-scheme: dark)" srcset="a.png">')).toBe(
      false
    );
  });

  it('finds quoted replies from common mail clients', () => {
    expect(hasQuotedHtml('<p>Hi</p><div class="gmail_quote gmail_quote_container">x</div>')).toBe(
      true
    );
    expect(hasQuotedHtml('<p>Hi</p><blockquote type="cite">x</blockquote>')).toBe(true);
    expect(hasQuotedHtml('<p>Hi</p><div id="divRplyFwdMsg">x</div>')).toBe(true);
    expect(
      hasQuotedHtml('<p>Hi</p><div id="mail-editor-reference-message-container">x</div>')
    ).toBe(true);
    expect(
      hasQuotedHtml(
        '<p>Hi</p><div style="border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in"><p><b>From:</b> Bob</p></div>'
      )
    ).toBe(true);
    expect(hasQuotedHtml('<p>Hi</p><blockquote>A quotation</blockquote>')).toBe(false);
  });

  it('hides quoted replies only when asked', () => {
    const html = '<p>Hi</p><div class="gmail_quote">x</div>';
    expect(buildEmailDocument(html, false, 'dark', true)).toContain(
      'html:not(:has(#quote-toggle-input:checked)) :is(.gmail_quote,'
    );
    expect(buildEmailDocument(html, false, 'dark')).not.toContain('.gmail_quote,');
  });
});

describe('inline images', () => {
  it('replaces cid references with attachment URLs and allows them in the CSP', async () => {
    const { replaceInlineImages, buildEmailDocument } = await import('./email-html');
    const urls = { 'logo@x': 'http://127.0.0.1:3000/attachments/7' };
    expect(replaceInlineImages('<img src="cid:logo@x"><img src="cid:other">', urls)).toEqual({
      html: '<img src="http://127.0.0.1:3000/attachments/7"><img src="cid:other">',
      sources: ['http://127.0.0.1:3000/attachments/'],
    });
    expect(buildEmailDocument('<img src="cid:logo%40x">', false, 'light', false, urls)).toContain(
      'img-src data: http://127.0.0.1:3000/attachments/;'
    );
  });
});
