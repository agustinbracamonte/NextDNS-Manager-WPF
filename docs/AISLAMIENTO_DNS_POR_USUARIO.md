# Investigación: aislamiento DNS por usuario

Estado: investigación. La versión actual **no** aísla DNS por usuario ni por sesión.
Este documento no autoriza desplegar una implementación experimental.

## Situación actual

El broker usa un único perfil y un único SID de control para el equipo. Al activar,
configura las interfaces de red para consultar el motor local y guarda una copia
de sus DNS en HKLM. Los cambios afectan a todos los usuarios que usan esas
interfaces; guardar perfiles de la interfaz por usuario no separa el tráfico.

La recuperación anterior guarda la intención de desactivar antes de restaurar
los DNS. Si una restauración falla, conserva la copia. La restauración actual
puede sobrescribir ajustes cambiados posteriormente por otra sesión o política.
Una copia histórica no acredita por sí sola la propiedad actual del DNS.

## Comparación con el cliente oficial de Windows

El instalador oficial estable `NextDNSSetup-3.0.13.exe`, inspeccionado sin
ejecutarlo ni instalarlo, contiene `NextDNSEngine.sys`, su archivo INF y un
catálogo de firma. El INF declara clase `WFPCALLOUTS`, un servicio de driver
kernel y dependencia de BFE. Las tres variantes inspeccionadas del driver
estaban firmadas digitalmente; sus catálogos tenían firma válida de Microsoft
Windows Hardware Compatibility Publisher. Es un mecanismo diferente al CLI
`nextdns.exe` empleado por Manager, que configura DNS en las interfaces.

Esta inspección estática confirma la presencia de un controlador WFP, pero
**no demuestra** si el cliente oficial distingue el usuario que originó cada
consulta, si separa sesiones simultáneas, ni cómo interactúa con la caché
compartida de DNS Client. La documentación oficial de despliegue describe
además una opción de perfil aplicable a todo el sistema. No reutilizar el
controlador oficial ni asumir que su licencia autoriza redistribuirlo.

* https://nextdns.io/download/windows/stable
* https://help.nextdns.io/t/83hsj8t/windows-client-mass-deployment-guide

## Límites que deben verificarse

* Las reglas de perfil `@usuario` del CLI seleccionan el usuario activo de la
  consola; no demuestran atribución de cada consulta de sesiones simultáneas.
* El servicio DNS Client y su caché intervienen en la resolución de Windows.
  Hay que medir si la identidad del solicitante se conserva en el punto de
  interceptación; el SID de un flujo de red no necesariamente es el del proceso
  que solicitó la resolución.
* WFP permite redirigir ciertos flujos mediante controladores callout; eso no
  demuestra, por sí solo, aislamiento de consultas resueltas por la caché o
  por el servicio DNS Client. DNS directo, DoH de aplicaciones, VPN, IPv4,
  IPv6, TCP y UDP tienen que evaluarse por separado.
* No se debe eliminar una copia DNS sin acreditar su recuperación, ni aplicar
  restauraciones globales de forma ciega al migrar a un futuro mecanismo.

## APIs investigadas para separar antes de la caché

Microsoft documenta `DnsSetApplicationSettings` desde Windows 11 (compilación
22000) para que una aplicación configure sus propios servidores, de forma
exclusiva o como respaldo. La API se invoca por la aplicación y su firma no
establece una política para todas las aplicaciones de una sesión. No acredita
por sí sola separación de la caché ni protección de las aplicaciones que no
la usan; tampoco cubre Windows 10.

WFP expone `NAME_RESOLUTION_CACHE_V4/V6` y condiciones de usuario y aplicación.
Microsoft describe estas capas como consultas de nombres recientemente
resueltos; las condiciones disponibles no demuestran que puedan elegir el
servidor de una consulta DNS ni sustituir su respuesta. Su existencia no es
evidencia de separación de la caché por sesión. En contraste, la capa ALE
Connect Redirect documenta redirección de conexiones TCP/UDP, no de resultados
entregados por la caché sin una conexión nueva.

Las pruebas de dos cuentas han observado reutilización de una respuesta de la
caché entre procesos de cuentas distintas. No equivalen a dos sesiones WTS y
no prueban qué ocurre en todas las configuraciones de Windows. No hay todavía
un componente de producción capaz de garantizar el aislamiento solicitado.

* https://learn.microsoft.com/en-us/windows/win32/api/windns/nf-windns-dnssetapplicationsettings
* https://learn.microsoft.com/en-us/windows-hardware/drivers/network/run-time-filtering-layer-identifiers
* https://learn.microsoft.com/en-us/windows/win32/fwp/filtering-conditions-available-at-each-filtering-layer
* https://learn.microsoft.com/en-us/windows-hardware/drivers/network/using-bind-or-connect-redirection

## Prototipo sintético de política SID/sesión

`prototypes/SessionSidFilteringPolicy` contiene un modelo puro que recibe
metadatos sintéticos y decide entre dejar el flujo intacto o asignar un perfil
para el par SID/sesión. El modelo no consulta Windows, no inspecciona paquetes,
no usa WFP, no cambia DNS ni se conecta a la aplicación o al servicio. Las
pruebas de `tests/SessionSidFilteringPolicyTests` solo ejercitan entradas
artificiales. Identidad desconocida, no confiable, no asignada o fuera del par
SID/sesión seleccionado produce `NoRedirect`: no bloquea DNS ajeno ni modifica
el flujo, incluida otra cuenta en la misma sesión. Esto tampoco garantiza
protección para el usuario seleccionado cuando no se puede atribuir su consulta.

El modelo distingue dos casos que no se deben tratar como equivalentes:

* **Flujo propio de un proceso per-user:** si el punto de captura puede
  acreditar el SID y el ID de sesión del propietario del flujo, la política
  busca una asignación exacta para ambos valores. Aquí significa un flujo DNS
  o DoH que el propio proceso emite; que una app solicite una resolución no
  implica que sea propietaria del flujo de salida, pues Windows DNS Client
  puede atenderla. La prueba sintética no demuestra que WFP entregue esa
  identidad en producción.
* **Flujo de Windows DNS Client (`Dnscache`):** el propietario del flujo puede
  ser el servicio compartido, no la aplicación que pidió resolver el nombre.
  Por eso el prototipo ignora ese propietario para seleccionar perfil y exige
  metadatos confiables del solicitante original. Si no están disponibles,
  deja el flujo intacto; no supone que el SID del servicio identifique a un
  usuario. Un hit de caché puede no generar un flujo DNS de salida que el filtro
  pueda evaluar.

Los indicadores de identidad confiable del prototipo son datos sintéticos de
entrada, no una fuente ni una validación de identidad implementada.

Esta política solo explora el comportamiento deseado ante datos ya atribuidos.
No acredita que Windows conserve la identidad del solicitante al pasar por
`Dnscache`, ni que un driver WFP pueda recuperarla. No hay driver ni filtro
instalado o implementado por este prototipo, y no constituye aislamiento DNS
por usuario.

## Validación mínima antes de publicar

Usar una instalación Windows desechable con al menos dos sesiones de usuarios
simultáneas y un servidor DNS de pruebas, sin usar la red de producción. Dos
procesos con credenciales distintas en una única sesión no satisfacen el requisito
de sesiones simultáneas. Mantener un control de las configuraciones DNS de cada
adaptador antes y después de toda la prueba.

1. Configurar respuestas centinela distintas para las sesiones A y B y demostrar
   que ninguna recibe el resultado o perfil de la otra, con caché fría y caliente.
2. Repetir con DNS Client, conexiones DNS directas UDP/TCP e IPv4/IPv6, y con
   aplicaciones que usan DoH propio. Documentar cualquier tráfico no cubierto.
3. Ensayar inicio y cierre de sesión, bloqueo, reconexión y sesiones simultáneas
   de consola y RDP. Verificar que activar, desactivar o cerrar A no cambie B.
4. Comparar íntegramente la configuración de DNS de cada adaptador antes y
   después, incluidos DHCP y DNS estático; incluir adaptadores virtuales y VPN.
5. Inyectar fallo del proxy, interrupción, actualización y desinstalación; la
   ausencia de contaminación entre usuarios y la recuperación deben verificarse.

No publicar una versión con garantía de aislamiento hasta que se completen estas
pruebas en el mecanismo realmente implementado. Registrar límites de cobertura.

## Observer experimental WFP

`prototypes/WfpDnsObserver` lee, sin cambiarlo, el historial existente con
`netsh wfp show netevents` y resume eventos TCP/UDP con puerto remoto 53. No
activa la recolección, no registra filtros ni callouts y no instala un driver.
El workflow manual lo consulta solo en un runner Windows efímero; el uso local
se limita a `--help` y `--self-test`. Para obtener el XML, `netsh` lo escribe en
un archivo temporal aleatorio que el observer lee en memoria y elimina en
`finally`; no se imprime ni se adjunta el XML bruto.

Microsoft documenta que los encabezados de net events pueden llevar `userId` y
`appId`, y que WFP Logging registra principalmente paquetes descartados e
incidencias IPsec. La salida usa alias de usuario por ejecución y no muestra SID,
ruta de aplicación ni nombre DNS. Si no aparecen eventos, el resultado es
inconcluso: no prueba que no hubiera consultas o que una identidad no se haya
propagado a través de DNS Client. Tampoco es evidencia de aislamiento por sesión.

## Medición del resolver predeterminado en CI

El workflow manual `.github/workflows/wfp-dns-flow-identity.yml` también ejecuta
`Dns.GetHostAddresses` bajo dos cuentas temporales, cada una con un nombre
aleatorio `.invalid`. Verifica el PID y SID del proceso que hizo la llamada y
clasifica eventos WFP 5156 de puerto 53 que aparezcan durante esa ventana por
PID: proceso de consulta, proceso que aloja `Dnscache`, otro proceso o sin
evento. Un PID ajeno se etiqueta `other_process` sin consultar su SID ni su
imagen; el SID del solicitante no se deduce del PID del proceso que aloja
`Dnscache`.

Esta parte usa el DNS ya configurado en el runner hospedado: puede enviar los
nombres `.invalid` a ese resolver, pero no cambia DNS de adaptadores ni
servicios. La coincidencia de tiempo no acredita causalidad porque el evento
5156 no contiene el nombre consultado. Si el runner usa DNS sobre HTTPS o no se
observa un evento del puerto 53 en la ventana, el resultado es inconcluso. Las
dos cuentas son procesos de una sola sesión WTS; la medición no prueba
aislamiento entre sesiones, caché ni perfiles de NextDNS Manager. El resultado
informa sobre el PID propietario observado en un runner efímero, no sobre la
identidad del solicitante ni el aislamiento en producción.

Referencias oficiales:

* https://learn.microsoft.com/en-us/windows/win32/fwp/logging
* https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/netsh-wfp
* https://learn.microsoft.com/en-us/windows/win32/api/fwpmtypes/ns-fwpmtypes-fwpm_net_event_header2
* https://learn.microsoft.com/en-us/windows/win32/api/fwpmtypes/ns-fwpmtypes-fwpm_net_event_enum_template0

## Referencias

* https://github.com/nextdns/nextdns/wiki/Conditional-Profile
* https://github.com/nextdns/nextdns/blob/v1.50.2/host/user_windows.go
* https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-wtsgetactiveconsolesessionid
* https://learn.microsoft.com/en-us/windows-server/networking/dns/queries-lookups
* https://learn.microsoft.com/en-us/windows-hardware/drivers/network/using-bind-or-connect-redirection
