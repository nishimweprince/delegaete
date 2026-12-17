# Original V1 history fixture

`v1-history.sql` freezes the schema from commit `a61543a` and records its GRDB migration identifier. The remaining rows are synthetic history in the original database format. The test builds a database from this file, then opens it through the current app's store, runs launch recovery, and reads the saved session through the current APIs.

Keep this fixture on its original schema when adding migrations. Add a separate fixture for a later schema when its history also needs an upgrade check.
