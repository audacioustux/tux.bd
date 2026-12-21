# Keep the same history on every persistent dataset, including those not
# replicated off-machine. Syncoid prunes the receiver to match the sender.
lib: datasets: lib.genAttrs datasets (_: {
  hourly = 24;
  daily = 14;
  monthly = 3;
  autosnap = true;
  autoprune = true;
})
