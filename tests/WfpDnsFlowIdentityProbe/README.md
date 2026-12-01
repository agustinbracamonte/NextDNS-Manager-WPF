# Probe experimental de identidad de flujo WFP

El workflow manual `wfp-dns-flow-identity.yml` ejecuta este probe en un runner
Windows hospedado y desechable. Crea dos cuentas locales temporales, dos
servidores DNS UDP falsos ligados únicamente a `127.0.0.2:53` y `127.0.0.3:53`,
y nombres aleatorios bajo `.invalid`. Cada cuenta ejecuta una consulta con
`DnsQueryEx` (servidor loopback explícito, caché y HOSTS omitidos), un control
UDP directo y una llamada `Dns.GetHostAddresses` para un nombre aleatorio
distinto por medio del resolver predeterminado del runner.

El script habilita temporalmente `SeSecurityPrivilege` solo en el token del
proceso del runner, activa el éxito de la subcategoría de auditoría WFP
Filtering Platform Connection, lee eventos 5156 durante una ventana breve y
restaura el comportamiento previo de auditoría y el estado del privilegio. Si
la consulta devuelve cero, la escritura usa `POLICY_AUDIT_EVENT_NONE` porque
cero significa “no cambiar” al escribir; la lectura posterior se compara con
el cero original. Los controles UDP directos deben corresponder al PID conocido
del proceso y al SID de su cuenta de prueba. En los otros eventos solo se
compara el PID contra los dos procesos conocidos (caller y host de `Dnscache`);
un PID ajeno se etiqueta sin consultar su SID ni su imagen.

Es una medición de auditoría: no instala filtros, proveedores ni callouts WFP.

El experimento no cambia DNS de adaptadores, NRPT, HOSTS, firewall ni servicios.
Compara las direcciones DNS de adaptadores antes y después. Las llamadas al
resolver predeterminado **sí envían los nombres aleatorios `.invalid` al DNS que
ya tenga configurado el runner**; no cambian ese destino. Solo debe ejecutarse
en el runner hospedado; rechaza ejecuciones locales. Los SID, nombres de
consulta, direcciones DNS, PID ajenos e imágenes de proceso no se imprimen ni se
suben como artefactos.

## Alcance y límites

El evento 5156 registra PID y aplicación, pero no incluye el SID local del
solicitante ni el nombre consultado. La llamada al resolver predeterminado se
verifica en el proceso temporal mediante su propio PID, SID y el resultado
sanitizado de la llamada. Los eventos 5156 de puerto 53 que caen dentro de esa
ventana se clasifican como `caller_process`, `dns_client_host_process`,
`other_process` o `pid_unavailable`; si no hubo evento se informa
`not_observed` y el resultado queda inconcluso para esa ventana. Un PID ajeno se
etiqueta `other_process` sin consultar su SID ni su imagen; la coincidencia es
temporal y no prueba que ese evento corresponda causalmente al nombre de prueba.
Un PID del proceso que aloja `Dnscache` tampoco revela la identidad del
solicitante original. DNS sobre HTTPS o un flujo UDP compartido pueden dejar la
ventana sin evento 5156. La prueba no afirma que un filtro WFP pueda recuperar
la identidad original.

Las consultas explícitas y el control UDP usan servidores de loopback y no
dependen de la configuración DNS del runner. Las llamadas al resolver
predeterminado son una medición separada: pueden salir por el DNS existente del
runner, y se usan nombres aleatorios `.invalid` para no consultar nombres de
usuario. Esto no prueba DNS de sesiones WTS simultáneas, aislamiento de
NextDNS Manager, caché compartida, DNS TCP, IPv6 ni DoH propio de aplicaciones.
Las dos cuentas temporales son procesos distintos en la sesión interactiva del
runner, no dos sesiones WTS.

El PID y el SID del proceso de consulta se comparan con los de su cuenta
efímera; para el host de `Dnscache` se usa solo el PID del servicio. No se crea
ni se prueba una identidad AppContainer/package SID.

La auditoría de conexiones WFP puede generar muchos eventos. Se habilita solo
durante este experimento en un runner efímero, limitado a unos segundos, y se
restaura en `finally`. El flujo no borra el Security log.

Referencias técnicas:

* [Microsoft: evento 5156 de Filtering Platform](https://learn.microsoft.com/en-us/windows/security/threat-protection/auditing/event-5156)
* [Microsoft: auditoría y logging de WFP](https://learn.microsoft.com/en-us/windows/win32/fwp/auditing-and-logging)
* [Microsoft: estructura `AUDIT_POLICY_INFORMATION`](https://learn.microsoft.com/en-us/windows/win32/api/ntsecapi/ns-ntsecapi-audit_policy_information)
