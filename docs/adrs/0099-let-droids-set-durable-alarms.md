# 0099: Let Droids set durable alarms

## Status

Moved to [droids ADR 0016](https://github.com/akonwi/droids/blob/main/docs/adrs/0016-let-droids-set-durable-alarms.md) with the runtime
([ADR 0104](./0104-consume-droids-as-an-external-module.md)). The text
as accepted here is at [0099 in Kit commit f2ea6aa8](https://github.com/akonwi/kit/blob/f2ea6aa85281a2b3958f581cce95417329abd790/docs/adrs/0099-let-droids-set-durable-alarms.md).

## Kit

Kit Server opens one scheduler in its own home and enables the tools for
persistent primary sessions. It loads the target through the session manager
and follows alarm turns through the ordinary queue follower. Alarms appear as
existing boundary events and context records, not composer drafts or user
messages. Deleted and archived sessions no longer receive alarms. The server
closes its scheduler before tearing down session runtimes.
