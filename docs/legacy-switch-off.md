# Switching the old booking system off (VAY-1363)

`infra/legacy_switch_off.auto.tfvars.json` sets `legacy_system_switched_off`. Merging it runs the five old
services (booking-frontend, booking-backend, booking-admin, pms-frontend, pms-backend) at 0 tasks. Their
addresses, including the old hotel domains, then answer a short "closed" page (503). Nothing is deleted.

Kalima is the exception. It has a live page on the new system, so `www.kalimalombok.com` and
`kalimahotellombok.booking.vayada.com` redirect (302) to `kalima-hotel-lombok.next-booking.vayada.com`. Keep its
domain in `infra/legacy_booking_domains.auto.tfvars.json` until it moves for real (VAY-2616): a domain the new
system has verified would send guests round in a loop. Taking it off that list also takes it out of the redirect.

## Before merging

1. Flamur has said go, knowing the upcoming stays, open payouts and Channex links of the old hotels. Once the
   old PMS stops, it no longer updates prices or rooms on Booking.com or Airbnb and no longer fetches bookings.
2. A backup taken right before, and its restore test, passed (`docs/legacy-archive.md`).

Stripe events sent to `pms-api.vayada.com` fail from then on, and Stripe retries them for a limited time. Move
or close those Stripe endpoints first (VAY-947).

## After merging

- Check that the five services show 0 running tasks and that an old hotel page shows the closed text.
- Check that Kalima's domain opens its new page, and check `next-api.vayada.com/health`.
- Take the final backup under a new name and run its restore test. It still works with the services at 0.
- Watch for 30 days. Only then may services, rules, DNS, secrets and databases be deleted, in later PRs.

## Undo

Revert the PR. The services start again with the same images and settings. The addresses point back to them at
once, so they answer 503 for a few minutes until the tasks are healthy.
