---
title: 'XWiki Macros Showcase'
layout: 'page'
---

Folio renders front matter and XWiki macro lines from wiki-as-code pages. Put the caret in a
block to edit its source.

## Collapsible boxes

{{showhide showmessage="▸ Show links" hidemessage="▾ Hide links"}}
{{html}}<ul><li><a href="https://example.com/a">First link</a></li><li><a href="https://example.com/b">Second link</a></li></ul>{{/html}}
{{/showhide}}

{{showhide showmessage="▸ Show the notes" hidemessage="▾ Hide the notes"}}
Plain wiki text with a [link](https://example.com/notes).
{{/showhide}}

## Embeds

Embeds show as link cards. To load them live, set Settings → Remote Media → Trusted Embed
Domains (and a Session Cookie File for pages that need a login).

{{iframe url="https://example.com/status" width="100%" height="400"/}}

{{include reference="Team.Calendar.WebHome"/}}

## Site-specific macros

Add a Wiki Embed Template for a macro, for example
`transclude:Status.Badge = image https://status.example.com/{args.service}.svg`.
Macros without a template show their parameters.

{{transclude name="Status.Badge" args="service=api"/}}

{{chart name="Weekly tickets" args="team=example|by=week"/}}
