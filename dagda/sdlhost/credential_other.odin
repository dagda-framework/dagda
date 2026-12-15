#+build !darwin
#+build !windows
#+build !linux
package sdlhost

// Fallback credential store backend for unsupported targets (#351).

@(private = "package")
platform_credential_set :: proc(service: string, account: string, secret: string) -> Credential_Error {
	_ = service
	_ = account
	_ = secret
	return .Unsupported
}

@(private = "package")
platform_credential_get :: proc(service: string, account: string, allocator := context.allocator) -> (secret: string, err: Credential_Error) {
	_ = service
	_ = account
	_ = allocator
	return "", .Unsupported
}

@(private = "package")
platform_credential_delete :: proc(service: string, account: string) -> Credential_Error {
	_ = service
	_ = account
	return .Unsupported
}
