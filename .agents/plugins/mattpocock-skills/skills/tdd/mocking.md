# When to Mock

Mock at **system boundaries** only:

- External APIs (payment, email, etc.)
- Databases (sometimes — prefer test DB)
- Time/randomness
- File system (sometimes)

Don't mock:

- Your own classes/modules
- Internal collaborators
- Anything you control

## Designing for Mockability

At system boundaries, design interfaces that are easy to mock:

1. **Use dependency injection**: pass external dependencies in rather than creating them internally.
2. **Prefer specific operation interfaces over generic fetchers**: create specific functions for each external operation instead of one generic function with conditional logic so each mock returns one clear shape with type safety.
