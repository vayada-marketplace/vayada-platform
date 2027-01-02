# Switching the old booking system off (VAY-1363)

`infra/legacy_switch_off.auto.tfvars.json` sets `legacy_system_switched_off`. Merging it runs the five old
services (booking-frontend, booking-backend, booking-admin, pms-frontend, pms-backend) at 0 tasks. Their
addresses, including the old hotel domains, then answer a short "closed" page (503). Nothing is deleted.

## Before merging

1. Flamur has decided what happens to the upcoming stays, open payouts and Channex links of the old hotels.
2. Kalima has moved and `www.kalimalombok.com` is out of `infra/legacy_booking_domains.auto.tfvars.json`
   (VAY-2616). Until then the Terraform plan stops with "can't be switched off yet".
3. Each hotel that sells on Booking.com or Airbnb through the old PMS has that link closed. Once the old PMS
   stops, it no longer updates prices or rooms there and no longer fetches new bookings.
4. A backup and its restore test passed (`docs/legacy-archive.md`).

Stripe events sent to `pms-api.vayada.com` fail from then on, and Stripe retries them for a limited time. Move
or close those Stripe endpoints first (VAY-947).

## After merging

- Check that the five services show 0 running tasks and that an old hotel page shows the closed text.
- Check `next-api.vayada.com/health` and a new booking page.
- Take the final backup under a new name and run its restore test. It still works with the services at 0.
- Watch for 30 days. Only then may services, rules, DNS, secrets and databases be deleted, in later PRs.

## Undo

Revert the PR. The services start again with the same images and settings. The addresses point back to them at
once, so they answer 503 for a few minutes until the tasks are healthy.
