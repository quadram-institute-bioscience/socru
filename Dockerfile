FROM continuumio/miniconda3

RUN conda config --add channels defaults \
 && conda config --add channels bioconda \
 && conda config --add channels conda-forge \
 && conda install -y python=3.9 barrnap blast \
 && conda clean -afy

RUN pip install git+https://github.com/quadram-institute-bioscience/socru.git
