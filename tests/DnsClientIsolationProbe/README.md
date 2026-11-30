# Probe del DNS Client de Windows

Este experimento manual de GitHub Actions crea dos cuentas locales efímeras y dos servidores DNS UDP mínimos ligados a `127.0.0.2:53` y `127.0.0.3:53`. Cada cuenta ejecuta `DnsQueryEx` con el mismo nombre aleatorio `.invalid`, su servidor explícito y un centinela reservado distinto. Las consultas omiten la caché y `HOSTS`; el script comprueba que los dos SID recibieron la respuesta asignada y que las direcciones DNS de todos los adaptadores coinciden antes y después.

El flujo no cambia DNS de adaptadores, NRPT, `HOSTS`, firewall ni el resolver predeterminado. Solo debe ejecutarse en el runner hospedado descartable de GitHub; el script rechaza ejecuciones locales.

## Alcance

Esto demuestra que dos procesos con SID distintos pueden realizar consultas por la API DNS de Windows a destinos de prueba explícitos en loopback y que se recibieron respuestas distintas. Es un control independiente de transporte y contexto de proceso; **no demuestra aislamiento de NextDNS Manager**, asociación por SID del servicio `Dnscache`, selección del resolver predeterminado, coexistencia de sesiones WTS, aislamiento de caché bajo `GetAddrInfo`, tráfico interceptado por WFP, DNS TCP/IPv6 ni DoH propio de aplicaciones.

La lista `pDnsServerList` de `DnsQueryEx` se establece en el proceso de prueba para evitar configurar la red del runner. Por esa razón, este probe no sustituye una prueba de extremo a extremo del mecanismo que eventualmente aplique perfiles por usuario.
