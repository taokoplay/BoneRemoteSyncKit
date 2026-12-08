// Unified public entry point. Re-export the original modules so their public types,
// protocol conformances and extensions keep the same identity for existing clients.
// @_exported is a Swift compiler underscored attribute; consumer tests cover this
// deliberate compatibility boundary without duplicating API types or forwarding methods.
@_exported import BoneRemoteSyncCore
@_exported import BoneRemoteSyncLocal
@_exported import BoneRemoteSyncICloud
@_exported import BoneRemoteSyncWebDAV
@_exported import BoneRemoteSyncOneDrive
@_exported import BoneRemoteSyncOPDS
@_exported import BoneRemoteSyncBaidu
@_exported import BoneRemoteSyncGuangyapan
@_exported import BoneRemoteSyncContent
@_exported import BoneRemoteSyncKomga
@_exported import BoneRemoteSyncKavita
@_exported import BoneRemoteSyncAudiobookshelf
@_exported import BoneRemoteSyncBrowser

@_exported import BoneRemoteSyncCatalog
@_exported import BoneRemoteSyncTransfer
