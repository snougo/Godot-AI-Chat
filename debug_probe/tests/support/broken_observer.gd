extends RefCounted

# Test observer that violates the contract: it implements neither key() nor collect(). The
# contract self-check must name it in the hello instead of aborting startup.
