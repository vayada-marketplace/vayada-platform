# Archive of the old booking system (VAY-1363)

The old booking system (pms-api, booking-api and their three web apps) is being switched off. Its hotels
don't move to the new system, so its data is kept here instead:

| In `s3://vayada-legacy-archive-269416271598` | What |
|---|---|
| `databases/<name>/archive.tar` | one `pg_dump` (custom format) and the exact row counts per table for `vayada_pms_db`, `vayada_booking_db` and `vayada_auth_db`, with checksums |
| `photos/vayada-uploads-prod/rooms/`, `.../listings/` | every photo the old databases link to |

Left out on purpose: the rows of `affiliate_clicks` (visitors' IP addresses, VAY-2236), creators' photos,
the old Marketplace database and the new system's own files.

The dumps hold personal data of guests. The bucket (`infra/legacy_archive.tf`) is
private, encrypted and versioned, and its policy lets only the operator (`VayadaUser`) or the account root
touch objects. Nothing expires by itself: how long to keep it is not decided yet.

## Run it

From the operator's machine with the `vayada` AWS profile, after `infra/legacy_archive.tf` is applied:

```bash
python3 scripts/legacy-archive.py backup 2027-01-first        # dump, a few minutes
python3 scripts/legacy-archive.py restore-test 2027-01-first  # restore into a throwaway server, compare counts
python3 scripts/legacy-archive.py photos                      # copy, compare every photo
```

- `backup` starts one disposable ECS task that reads the three databases in read-only snapshots. It refuses a
  name that already exists. Run it again with a new name after the old services are at zero: that final
  backup has the last bookings.
- `restore-test` downloads the saved archive, checks its checksums, restores it in a server that lives only
  inside that task and fails if any table's row count differs.
- The tasks have no AWS role. Each gets one presigned link to one object, valid for an hour.
- Delete old databases only after `restore-test` passed on the final backup.

## Get data back

`aws --profile vayada s3 cp s3://vayada-legacy-archive-269416271598/databases/<name>/archive.tar .`, unpack it,
then `pg_restore --no-owner --no-acl --dbname=<empty database> <database>.dump` with PostgreSQL 17.
