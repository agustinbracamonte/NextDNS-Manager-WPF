# Probe experimental de identidad de flujo WFP

El workflow manual `wfp-dns-flow-identity.yml` publica este probe en un runner
Windows hospedado y desechable. Crea dos cuentas locales temporales, dos
servidores DNS UDP falsos ligados únicamente a `127.0.0.2:53` y `127.0.0.3:53`,
y nombres aleatorios bajo `.invalid`. Cada cuenta ejecuta una consulta con
`DnsQueryEx` (servidor loopback explícito, caché y HOSTS omitidos) y un control
UDP directo. Las respuestas son direcciones reservadas de documentación.

El script habilita temporalmente `SeSecurityPrivilege` solo en el token del
proceso del runner, activa el éxito de la subcategoría de auditoría WFP
Filtering Platform Connection, lee eventos 5156 durante una ventana breve y
restaura el comportamiento previo de auditoría y el estado del privilegio. Si
la consulta devuelve cero, la escritura usa `POLICY_AUDIT_EVENT_NONE` porque
cero significa “no cambiar” al escribir; la lectura posterior se compara con
el cero original. El evento se correlaciona por PID y
aplicación con el SID del token vivo del proceso observado. Los controles UDP
directos deben corresponder al PID y SID de su cuenta de prueba; las consultas
por la API DNS solo informan qué PID/token apareció para ese flujo.

Es una medición de auditoría: no instala filtros, proveedores ni callouts WFP.

El experimento no escribe DNS en adaptadores, NRPT, HOSTS, firewall ni el
resolver predeterminado. Compara las direcciones DNS de adaptadores antes y
después. Solo debe ejecutarse en el runner hospedado; rechaza ejecuciones
locales. Los detalles de eventos y SID se mantienen en el runner y no se
suben como artefactos.

## Alcance y límites

El evento 5156 registra campos como PID y aplicación, pero no incluye el SID
local del solicitante. El SID que el probe obtiene corresponde al token del
proceso asociado al PID de flujo. Si la consulta DNS se reenvía por un servicio
compartido, el PID/token del flujo puede pertenecer a `Dnscache`; esa observación
no revela qué aplicación inició la consulta. Tampoco prueba que un filtro WFP
pueda identificar al solicitante original.

`DnsQueryEx` se dirige a un servidor explícito de loopback para que la prueba
no dependa de la configuración DNS del runner ni envíe nombres a una red real.
Por eso no prueba el resolver predeterminado, DNS de sesiones WTS simultáneas,
aislamiento de NextDNS Manager, caché compartida, TCP, IPv6 ni DoH propio de
aplicaciones. Dos procesos con SID distintos no equivalen a dos sesiones
interactivas.

El SID del proceso de consulta se compara con el SID de su cuenta efímera y el
SID del proceso del servicio DNS Client. No se crea ni se prueba una identidad
AppContainer/package SID.

La auditoría de conexiones WFP puede generar muchos eventos. Se habilita solo
durante este experimento en un runner efímero, limitado a unos segundos, y se
restaura en `finally`. El flujo no borra el Security log.

Referencias técnicas:

* [Microsoft: evento 5156 de Filtering Platform](https://learn.microsoft.com/en-us/windows/security/threat-protection/auditing/event-5156)
* [Microsoft: auditoría y logging de WFP](https://learn.microsoft.com/en-us/windows/win32/fwp/auditing-and-logging)
* [Microsoft: estructura `AUDIT_POLICY_INFORMATION`](https://learn.microsoft.com/en-us/windows/win32/api/ntsecapi/ns-ntsecapi-audit_policy_information)
