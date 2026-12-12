Immich
======

Cleanup:
```
dc exec -it folder-album-creator /bin/sh -c "DELETE_CONFIRM=1 MODE=CLEANUP /script/immich_auto_album.sh"
```

Create:
```
dc exec -it folder-album-creator /bin/sh -c "UNATTENDED=1 /script/immich_auto_album.sh"
```
