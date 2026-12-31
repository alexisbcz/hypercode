# Security

## Reporting a problem

Please don't open a public issue for a security problem. On the repository page, open **Security**, then **Report a vulnerability**. If that button isn't there, send a direct message to [@alexisbouchez](https://x.com/alexisbouchez) without the details, and we'll agree on a private place to talk.

Say which commit you built, what you did, and include a file or folder that shows the problem if you have one.

## What to expect today

- **There has been no security review.** The code is new, and it reads files, runs programs and talks to language servers.
- **Folders can be hostile.** Restricted Mode is meant to stop an untrusted folder from running anything, but nobody has tried to break it yet. Don't open folders you don't trust.
- **The builds are not notarised.** Only run one that you built yourself.

Fixes go to `main`; there are no releases yet.
