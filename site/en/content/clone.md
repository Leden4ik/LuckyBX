# Copy of a site

To check an update or a new design, make a copy of the site under another domain:

```
luckybx site clone shop.example.com test.example.com
```

The copy has its own database, its own cache and its own background jobs. The original does not change.

> [!warn]
> The copy sends letters too, but through the server itself: the original's mail service is not connected to it. If it is a test site, turn off sending in the Bitrix settings so that customers do not get anything extra.

Before copying, check free space: you need as much again as the site and its database take. A 3.4 GB portal was copied in three and a half minutes.

The copy uses the built-in search even if the original has OpenSearch or Sphinx. It can be switched as described on the [Search](search.md) page.

A linked site cannot be copied, copy the main one.
