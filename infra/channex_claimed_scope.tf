# VAY-2108: Channex for hotels handed over to the target. "off" keeps the
# VAY-2055 connection-only scope. "booking" also pulls and ingests Channex
# bookings, every 5 minutes, for hotels that have an active binding claim and
# are listed below. "booking_ari" (P2) additionally runs ARI and published-offer
# provisioning for those hotels on the worker's claimed database scope (app 0519,
# admitted by the platform claimed grant), with markups and messaging still
# observe_only. Each change is a reviewed Terraform change, made only while
# next-api runs an image listed in scripts/next-api-channex-claimed-compatible-images.txt
# ("booking"), and also in scripts/next-api-channex-claimed-ari-compatible-images.txt
# ("booking_ari"): an older image refuses the shape at startup.
variable "channex_claimed_scope" {
  type        = string
  default     = "off"
  description = "Channex scope for claimed hotels on vayada-next-api: off, booking or booking_ari."

  validation {
    condition     = contains(["off", "booking", "booking_ari"], var.channex_claimed_scope)
    error_message = "channex_claimed_scope must be off, booking or booking_ari."
  }
}

variable "channex_owned_property_ids" {
  type        = list(string)
  default     = []
  description = "Target property UUIDs next-api may run Channex booking sync for (PMS_CHANNEX_OWNED_PROPERTY_IDS). Non-empty exactly when the claimed scope is on: the app refuses the claimed scope without the variable, and an empty ECS environment value is not relied on."

  validation {
    condition = (
      alltrue([for id in var.channex_owned_property_ids : can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", id))]) &&
      length(distinct(var.channex_owned_property_ids)) == length(var.channex_owned_property_ids) &&
      # Staging and test rows that sit in the production database (app migration 0432).
      length(setintersection(toset(var.channex_owned_property_ids), toset([
        "17621565-40b5-4ebc-8727-3a301ac947a2", "46906724-72cb-4acf-a2eb-b740a3bdbcf7",
        "65f6b2fc-c783-4963-9d6b-a85f82319769", "8f4c1e47-3de1-4150-8bde-ad031a013842",
      ]))) == 0
    )
    error_message = "channex_owned_property_ids must be distinct lowercase UUIDs and must not name a reserved staging or test property."
  }
}

# VAY-2654 (self-serve channel manager, VAY-2652): "claims" makes next-api also own every hotel with an
# active self-serve or handover claim on a connected or degraded binding with unreserved ids
# (PMS_CHANNEX_OWNERSHIP=claims), read from the database at start and every minute, so a hotel that
# connects itself needs no Terraform change. Enable claims (Booking Admin's Airbnb import) never count.
# "list" (the default) owns exactly channex_owned_property_ids and adds nothing to the task definition.
# Only with the claimed scope, and only while next-api runs an image with app #4509: an older image
# ignores the setting and keeps the list. Before switching, run the app's CHANNEX_OWNED_HOTELS_SQL
# read-only in production and confirm it returns only the hotels meant to be owned (on 2026-12-10:
# Tiga and Aether). Under "claims" an attach alone makes a hotel owned. A canary never inherits it
# (scripts/deploy-next-maps-canary.py), and a paused deploy keeps it only next to the claimed booking
# shape (scripts/pause-next-api-channex-worker.py). Undo: set "list" and apply.
variable "channex_claimed_ownership" {
  type        = string
  default     = "list"
  description = "How next-api reads its owned Channex hotels under the claimed scope (PMS_CHANNEX_OWNERSHIP): list or claims."

  validation {
    condition     = contains(["list", "claims"], var.channex_claimed_ownership)
    error_message = "channex_claimed_ownership must be list or claims."
  }
}

# VAY-2108 D3: ongoing offer ARI delivery (PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED). It is the only path
# that keeps a published offer's Channex rate plan current after activation and that sends
# stop_sell false once the runner's open-sales command opened the offer. The app refuses it without
# a mutating ARI sync, and the worker boundary then needs the delivery grant (scripts/
# channex-management-worker-database.mjs --grant-channex-delivery-worker), so it is on only with
# booking_ari and an image on scripts/next-api-channex-delivery-worker-images.txt.
variable "channex_offer_ari_delivery_enabled" {
  type        = bool
  default     = false
  description = "Ongoing Channex offer ARI delivery for owned, claimed hotels on vayada-next-api; requires channex_claimed_scope = booking_ari."
}

# VAY-2565: batched Channex availability (PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS), per hotel,
# Aether first, then Tiga. A listed hotel's availability goes to Channex as up to 100 values per send
# instead of one night per send. The app refuses the list without a mutating ARI sync, and the worker
# boundary then needs the batch grant (scripts/channex-management-worker-database.mjs
# --grant-channex-batch-worker), so a hotel is listed only with booking_ari, only among the owned
# hotels, and only while next-api runs an image on scripts/next-api-channex-batch-worker-images.txt:
# tf-apply checks the running image and reruns the batch worker preflight before it rolls the list
# out, and the deploy guard refuses an unlisted image while a hotel is listed. Empty adds nothing to
# the task definition. Undo: empty the list and apply.
variable "channex_availability_batch_property_ids" {
  type        = list(string)
  default     = []
  description = "Owned, claimed hotels whose Channex availability next-api sends in batches (PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS); requires channex_claimed_scope = booking_ari."

  validation {
    condition = (
      alltrue([for id in var.channex_availability_batch_property_ids : can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", id))]) &&
      length(distinct(var.channex_availability_batch_property_ids)) == length(var.channex_availability_batch_property_ids)
    )
    error_message = "channex_availability_batch_property_ids must be distinct lowercase UUIDs."
  }
}

# VAY-2605 (decisions 243 and 245): Booking.com and Airbnb guest messages in the PMS Inbox, per hotel.
# PMS_CHANNEX_MESSAGE_PROPERTY_IDS: next-api imports a listed hotel's Channex message webhooks although
# CHANNEX_WEBHOOK_INTAKE_MODE stays observe_only (bookings keep the pull). PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS
# (a subset): staff of a listed hotel reply from the Inbox through Channex. PMS_CHANNEX_MESSAGING_MODE stays
# observe_only (no install_messaging, no OTA actions). Both run on the API runtime login and need no grant.
# A hotel is listed only among the owned hotels under the claimed scope (Terraform precondition; the app
# refuses anything else at startup). Each hotel also needs its own Channex webhook with event mask
# "message" (a Channex change, outside Terraform). An image without the lists ignores them. Empty adds
# nothing to the task definition. Undo replies: take the hotel off the reply list and apply. Undo all:
# switch the hotel's Channex webhook off (immediate), then empty both lists and apply.
variable "channex_message_property_ids" {
  type        = list(string)
  default     = []
  description = "Owned, claimed hotels whose Booking.com and Airbnb messages next-api imports into the PMS Inbox (PMS_CHANNEX_MESSAGE_PROPERTY_IDS)."

  validation {
    condition = (
      alltrue([for id in var.channex_message_property_ids : can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", id))]) &&
      length(distinct(var.channex_message_property_ids)) == length(var.channex_message_property_ids)
    )
    error_message = "channex_message_property_ids must be distinct lowercase UUIDs."
  }
}

variable "channex_message_reply_property_ids" {
  type        = list(string)
  default     = []
  description = "Hotels on channex_message_property_ids whose staff reply to Booking.com and Airbnb guests from the PMS Inbox (PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS)."

  validation {
    condition = (
      alltrue([for id in var.channex_message_reply_property_ids : can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", id))]) &&
      length(distinct(var.channex_message_reply_property_ids)) == length(var.channex_message_reply_property_ids)
    )
    error_message = "channex_message_reply_property_ids must be distinct lowercase UUIDs."
  }
}

# VAY-2656 (self-serve channel manager, part 2): the account owners of the pilot hotels may connect
# Channex themselves from the PMS (PMS_CHANNEX_SELF_SERVE=true, PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS):
# Start creates the hotel's Channex property, its room types and rates, opens sales (no channel is
# created, so nothing sells) and sends the year. Only with channex_claimed_scope = booking_ari, ownership
# from claims and the connection worker, an image with app #4531 (a self-serve claim needs app
# migration 0582's guard), and after the worker login's self-serve grant
# (scripts/run-target-database-runtime-preflight.sh --grant-channex-self-serve-worker <digest>). The
# pilot list names TEST ONLY hotels first; never a hotel on channex_owned_property_ids. Off (the
# default) adds nothing to the task definition. A canary never inherits it, and a paused deploy keeps
# it only with the shape above. Undo: set channex_self_serve = false, empty the list and apply; then
# revoke the grant (--revoke-channex-self-serve-worker <digest>). Channex keeps what was created.
variable "channex_self_serve" {
  type        = bool
  default     = false
  description = "Whether next-api lets the pilot hotels' owners set up Channex themselves (PMS_CHANNEX_SELF_SERVE)."
}

# VAY-2679: self-serve hotels send to Channex in batches; false goes back to one night per request
# (PMS_CHANNEX_SELF_SERVE_BATCH=false) without an app release. It doesn't follow channex_self_serve: with
# that off, connected hotels keep syncing in batches. True, the app's own default, adds nothing
# to the task definition. Owned hotels don't read it.
variable "channex_self_serve_batch" {
  type        = bool
  default     = true
  description = "Whether self-serve hotels send to Channex in batches (PMS_CHANNEX_SELF_SERVE_BATCH=false when off)."
}

# VAY-2684: which hotels' free rooms go to Channex before anything of a new rate
# (PMS_CHANNEX_FREE_ROOMS_FIRST). self_serve, the app's own default, adds nothing to the task definition;
# all adds the hotels on channex_owned_property_ids (Tiga, Aether), which needs its own yes; off keeps the
# old order for every hotel.
variable "channex_free_rooms_first" {
  type        = string
  default     = "self_serve"
  description = "Hotels whose free rooms go to Channex before a new rate (PMS_CHANNEX_FREE_ROOMS_FIRST): self_serve, all or off."

  validation {
    condition     = contains(["self_serve", "all", "off"], var.channex_free_rooms_first)
    error_message = "channex_free_rooms_first must be self_serve, all or off."
  }
}

# VAY-2675: which hotels' live rates get a changed meal plan in place on Channex, on the same rate
# (PMS_CHANNEX_OFFER_AUTO_UPDATE). off, the app's own default, adds nothing to the task definition;
# self_serve covers the hotels that connected themselves (the pilot); all also covers the hotels on
# channex_owned_property_ids (Tiga, Aether), which needs its own yes.
variable "channex_offer_auto_update" {
  type        = string
  default     = "off"
  description = "Hotels whose live rates get changed meals in place on Channex (PMS_CHANNEX_OFFER_AUTO_UPDATE): off, self_serve or all."

  validation {
    condition     = contains(["off", "self_serve", "all"], var.channex_offer_auto_update)
    error_message = "channex_offer_auto_update must be off, self_serve or all."
  }
}

# VAY-2652: every hotel owner may connect Booking.com themselves (PMS_CHANNEX_SELF_SERVE_ALL_OWNERS=true)
# instead of the pilot list: never the hotels on channex_owned_property_ids, the reserved test properties,
# or a hotel with a Channex claim, connection or import the set-up didn't make (the app checks). Needs
# channex_self_serve = true and an empty pilot list. Airbnb stays closed in the app. Undo: set it false
# (and channex_self_serve = false for the full rollback: close sales, wait for the stop-sell, revoke).
variable "channex_self_serve_all_owners" {
  type        = bool
  default     = false
  description = "Whether every hotel owner may start the self-serve Channex set-up instead of the pilot list (PMS_CHANNEX_SELF_SERVE_ALL_OWNERS)."
}

variable "channex_self_serve_property_ids" {
  type        = list(string)
  default     = []
  description = "The pilot hotels that may start the self-serve Channex set-up (PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS)."

  validation {
    condition = alltrue([
      for id in var.channex_self_serve_property_ids :
      can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", id))
    ]) && length(distinct(var.channex_self_serve_property_ids)) == length(var.channex_self_serve_property_ids)
    error_message = "channex_self_serve_property_ids must be distinct lowercase UUIDs."
  }
}
