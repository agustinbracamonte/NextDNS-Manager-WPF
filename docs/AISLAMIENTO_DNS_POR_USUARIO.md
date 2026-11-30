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

## Referencias

* https://github.com/nextdns/nextdns/wiki/Conditional-Profile
* https://github.com/nextdns/nextdns/blob/v1.50.2/host/user_windows.go
* https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-wtsgetactiveconsolesessionid
* https://learn.microsoft.com/en-us/windows-server/networking/dns/queries-lookups
* https://learn.microsoft.com/en-us/windows-hardware/drivers/network/using-bind-or-connect-redirection
