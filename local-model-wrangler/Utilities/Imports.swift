@_exported import AppState
@_exported import ChatCore
@_exported import CommandSecurity
@_exported import DesignSystem
@_exported import IndexDomain
@_exported import MCPClient
@_exported import Model
@_exported import ServerManagement
@_exported import Storage
@_exported import ToolDomain
@_exported import Utility

// `Model` and `AppState` both declare `ChatMessage` / `ChatSession`, and both are
// re-exported above, so an unqualified use inside this target would be ambiguous.
// These typealiases resolve it to the `AppState` reference types, which are what the
// app currently builds and streams into.
//
// This is transitional. The `Model` value types are the migration target (see their
// doc comments); once the conversation loop moves over, these two lines go away and
// the unqualified names resolve to `Model` instead.
public typealias ChatMessage = AppState.ChatMessage
public typealias ChatSession = AppState.ChatSession
