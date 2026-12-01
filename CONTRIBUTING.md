# Contributing Guidelines

There are many ways to contribute to World Chain Contracts.

## Troubleshooting

You can help other users in the community to solve their issues in the [Discord].

[Discord]: https://discord.com/invite/evefrontier

## Opening an issue

You can [open an issue] to suggest a feature or report a minor bug.

Before opening an issue, be sure to search through the existing open and closed issues, and consider posting a comment in one of those instead.

When requesting a new feature, include as many details as you can, especially around the use cases that motivate it. Features are prioritized according to the impact they may have on the ecosystem, so we appreciate information showing that the impact could be high.

[open an issue]: https://github.com/evefrontier/world-contracts/issues

## Submitting a pull request

If you would like to contribute code or documentation you may do so by forking the repository and submitting a pull request. Branch off `main` and target `main`; see [docs/releasing.md](docs/releasing.md).

Make sure to run linter and tests to make sure your pull request is good before submitting it.

Please keep the scope of your PR small. It's better to open multiple small PRs than one huge PR, as smaller PRs are easier to review and merge.

When opening the pull request you will be presented with a template and a series of instructions. Read through it carefully and follow all the steps. Expect a review and feedback from the maintainers afterwards.

## Code Contribution Guidelines

When contributing code to World Chain Contracts, please follow these guidelines:

### Architecture

Check the [current architecture ADR](docs/adr/0002-modular-architecture.md) for the design and
its rationale, and [`CONTEXT.md`](CONTEXT.md) for the domain glossary. (The earlier assembly
design is preserved as [ADR 0001](docs/adr/0001-assembly-architecture.md), superseded.)

### Move Conventions

Follow the repository conventions in [`docs/move-conventions.md`](docs/move-conventions.md),
which build on the official guidance:

- [Sui Move Concepts - Conventions](https://docs.sui.io/concepts/sui-move-concepts/conventions)
- [Move Book - Code Quality Checklist](https://move-book.com/guides/code-quality-checklist)
