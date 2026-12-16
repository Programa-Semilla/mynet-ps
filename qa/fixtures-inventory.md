# Fixtures inventory (black-box-safe)

Known reusable state of a freshly started instance (see `qa/config/target.yml`). Check it before
creating new test data. Extend it when a pass finds more.

- Two seeded attendees, `ada@example.com` and `grace@example.com` (password printed by the start
  command). They share one conference, `Product & Design Summit`; Ada is also registered for
  `Frontend Horizons`. Seeded conferences are dated relative to the day the instance starts.
- Seeded conversations between the two, with unread messages for Ada.
- One seeded operator for the administrative site; its credential is generated and printed by the
  start command (never written down in the repository).
